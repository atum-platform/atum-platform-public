-- REQ-TEAMSPACE-SIMPLE-BASE-01 · S2 · pgTAP Suite for Migration 0673
-- Covers:
--   1. Standing Rule 1 (RLS, revocations, SECURITY DEFINER, search_path, _pre_0673 owner-only,
--      0672 & 0655 predecessor ledgers 100% untouched)
--   2. App Review Hold Exclusion (c1c00001, c1c00002, reviewer-created company + transfer,
--      c1c00002 joining an already-adopted company retains predecessor route)
--   3. Decoupled Funding Initialization (preserves existing caps, disabled funding, payer stops;
--      initializes missing bounded caps without creating credit)
--   4. Fresh Signup Adoption (zero-balance company, host capacity, freeze, drain, ratelimit gate,
--      fresh finish + atomic serving partition, welcome suppression, zero legacy pair minting)
--   5. Abort-Before-Switch vs Fence-And-Repair-Forward-After-Switch (never rolls back to 2 writers)
--   6. Existing History-Bearing Company Adoption (retained cutover, freeze triggers blocking legacy
--      ensure/intake/lease/greeting/outbox, legacy pair retirement with financial close & receipts,
--      preserved old receipt reads, preserved _work teardown & purge per M0404/M0586)
--   7. Member Departure & Rejoin on Adopted Company (zero new legacy cos_pairs, fresh DM incarnation)
--   8. Negative Client-Trust, Extra-Keys, Forged-Controller, Cross-Company & Replay Checks
begin isolation level repeatable read;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();
\ir fixtures/0467_company_host.seed.sql

-- ── Helpers ──────────────────────────────────────────────────────────────────────────────────
create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_detail text;
begin
  execute p_sql;
  return 'no_error';
exception when others then
  get stacked diagnostics v_detail = pg_exception_detail;
  return sqlerrm || case when coalesce(v_detail, '') <> '' then ':' || v_detail else '' end;
end $$;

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
    raise exception using errcode = 'S2673', message = coalesce(v, '<null>');
  exception when sqlstate 'S2673' then
    return sqlerrm;
  end;
end $$;

create function pg_temp.g(p_name text) returns uuid language sql as $$ select current_setting(p_name)::uuid $$;

-- ── 1. Standing Rule 1 & Predecessor Integrity ───────────────────────────────────────────────
select is((select count(*)::int from pg_class c join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'atum_private' and c.relkind = 'r'
    and c.relname in (
      'company_s2_adoption_predecessors', 'company_s2_funding_defaults',
      'company_s2_host_capacities', 'company_agent_room_incarnations',
      'company_s2_adoptions', 'company_s2_adoption_pair_retirements'
    )
    and c.relrowsecurity), 6, 'all six new 0673 tables live in atum_private with RLS enabled');

select is((select count(*)::int from pg_class c join pg_namespace n on n.oid = c.relnamespace
  cross join unnest(array['anon', 'authenticated', 'service_role', 'ledger_service']) r(role)
  cross join unnest(array['select', 'insert', 'update', 'delete', 'truncate', 'references', 'trigger']) p(priv)
  where n.nspname = 'atum_private' and c.relkind = 'r'
    and c.relname in (
      'company_s2_adoption_predecessors', 'company_s2_funding_defaults',
      'company_s2_host_capacities', 'company_agent_room_incarnations',
      'company_s2_adoptions', 'company_s2_adoption_pair_retirements'
    )
    and has_table_privilege(r.role, c.oid, p.priv)), 0,
  'no client or service role holds any direct privilege on new 0673 tables');

select is((select count(*)::int from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  cross join unnest(array['public', 'anon', 'authenticated']) r(role)
  where n.nspname in ('atum', 'atum_private')
    and (
      p.proname like 'company\_s2\_adoption%'
      or p.proname like 'company\_s2\_host\_capacity%'
      or p.proname in (
        'company_s2_rollout_held', 'company_s2_company_adopted',
        'company_s2_legacy_frozen', 'company_s2_legacy_member_frozen',
        'company_funding_policy_initialize', 'company_funding_policy_on_workspace_create',
        'company_s2_retire_one_pair'
      )
      or p.proname like '%\_pre\_0673'
      or p.oid in (select signature::regprocedure from atum_private.company_s2_adoption_predecessors)
    )
    and has_function_privilege(r.role, p.oid, 'execute')), 0,
  'no 0673 function or _pre_0673 copy is executable by public, anon, or authenticated');

select is((select count(*)::int from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) acl
  where n.nspname in ('atum', 'atum_private') and p.proname like '%\_pre\_0673' and acl.grantee <> p.proowner), 0,
  'every _pre_0673 predecessor copy is strictly owner-only');

select is((select count(*)::int from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'atum'
    and (p.proname like 'company\_s2\_adoption%' or p.proname = 'company_s2_host_capacity_set')
    and (not p.prosecdef or not coalesce(p.proconfig @> array['search_path=pg_catalog, pg_temp'], false)
      or not has_function_privilege('service_role', p.oid, 'execute'))), 0,
  'all new atum S2 adoption RPCs are SECURITY DEFINER, pinned search_path, and service_role executable');

select is((select count(*)::int from atum_private.company_s2_adoption_predecessors), 15,
  'fifteen 0673 predecessors recorded');
select is((select count(*)::int from atum_private.company_s2_adoption_predecessors p
  where p.mode = 'wrap' and md5((select prosrc from pg_proc where oid = p.copy_signature::regprocedure)) = p.body_md5), 4,
  'all four wrapped predecessors have byte-identical _pre_0673 copies');
select is((select count(*)::int from atum_private.company_s2_adoption_predecessors p
  where md5((select prosrc from pg_proc where oid = p.signature::regprocedure)) = p.installed_md5), 15,
  'all fifteen 0673 installed bodies match the rollback MD5 ledger');
select is((select count(*)::int from atum_private.company_agent_rooms_predecessors p
  where md5((select prosrc from pg_proc where oid = p.signature::regprocedure)) = p.installed_md5), 14,
  'all fourteen 0672 predecessor installed_md5 hashes remain 100% untouched');
select is((select count(*)::int from atum_private.company_s2_predecessors p
  where md5((select prosrc from pg_proc where oid = p.signature::regprocedure)) = p.installed_md5), 14,
  'all fourteen 0655 predecessor installed_md5 hashes remain 100% untouched');

-- ── 2. App Review Hold Exclusion (c1c00001, c1c00002, reviewer-created company) ──────────────
insert into atum.principals(id, kind, state) values
  ('c1c00002-0000-4000-8000-000000000001'::uuid, 'human', 'active'),
  ('c1c00001-0000-4000-8000-000000000001'::uuid, 'organization', 'active'),
  ('67300000-0000-4000-8000-000000000010'::uuid, 'organization', 'active'),
  ('67300000-0000-4000-8000-000000000011'::uuid, 'agent', 'active'),
  ('67300000-0000-4000-8000-000000000012'::uuid, 'human', 'active')
on conflict (id) do nothing;

insert into atum.principal_identities(principal, issuer, subject) values
  ('c1c00002-0000-4000-8000-000000000001'::uuid, 'https://company-host.invalid', 'APPREVIEW673'),
  ('67300000-0000-4000-8000-000000000012'::uuid, 'https://company-host.invalid', 'FRESHOWNER673')
on conflict do nothing;

insert into atum_private.human_matrix_users(principal, issuer, mas_user, matrix_user) values
  ('c1c00002-0000-4000-8000-000000000001'::uuid, 'https://company-host.invalid', 'APPREVIEW673', '@appreview673:company-host.invalid'),
  ('67300000-0000-4000-8000-000000000012'::uuid, 'https://company-host.invalid', 'FRESHOWNER673', '@freshowner673:company-host.invalid')
on conflict do nothing;

insert into atum_private.company_workspaces(principal, issuer, display_name, created_by, owner)
values
  ('c1c00001-0000-4000-8000-000000000001'::uuid, 'https://company-host.invalid', 'Atum Review Team',
    'c1c00002-0000-4000-8000-000000000001'::uuid, 'c1c00002-0000-4000-8000-000000000001'::uuid),
  ('67300000-0000-4000-8000-000000000010'::uuid, 'https://company-host.invalid', 'Reviewer Created Org',
    'c1c00002-0000-4000-8000-000000000001'::uuid, 'c1c00002-0000-4000-8000-000000000001'::uuid);

-- Held workspaces must NOT receive auto-initialized funding policy from 0673 workspace trigger.
select is((select count(*)::int from atum_private.company_funding_policy
  where company in ('c1c00001-0000-4000-8000-000000000001'::uuid, '67300000-0000-4000-8000-000000000010'::uuid)),
  0, 'held App Review workspaces receive zero 0673 funding-init writes');

-- Transfer reviewer-created org to non-held owner: hold MUST persist and exclude from S2 adoption.
update atum_private.company_workspaces set owner = pg_temp.g('d0.owner')
  where principal = '67300000-0000-4000-8000-000000000010'::uuid;

select is(atum.company_s2_adoption_status('c1c00001-0000-4000-8000-000000000001'::uuid)->>'held', 'true',
  'read-only adoption status reports held=true for Atum Review Team c1c00001');
select is(atum.company_s2_adoption_status('c1c00001-0000-4000-8000-000000000001'::uuid)->>'state', 'unplanned',
  'Atum Review Team remains unplanned with zero writes');
select is(pg_temp.err($$select atum.company_s2_adoption_funding_initialize('c1c00001-0000-4000-8000-000000000001'::uuid)$$),
  'company_rollout_held:app_review_hold', 'funding initialization refuses Atum Review Team c1c00001');
select is(pg_temp.err($$select atum.company_s2_adoption_plan(
  'c1c00001-0000-4000-8000-000000000001'::uuid, '67300000-0000-4000-8000-000000000011'::uuid,
  jsonb_build_object('schemaVersion',1,'startedBy','ops','computer',gen_random_uuid(),'incarnation',gen_random_uuid(),
    'image','hermes:s2','homeRoot','/srv/h','credentialBinding','cred'))$$),
  'company_rollout_held:app_review_hold', 'adoption plan refuses Atum Review Team c1c00001');
select is(pg_temp.err($$select atum.company_s2_adoption_plan(
  '67300000-0000-4000-8000-000000000010'::uuid, '67300000-0000-4000-8000-000000000011'::uuid,
  jsonb_build_object('schemaVersion',1,'startedBy','ops','computer',gen_random_uuid(),'incarnation',gen_random_uuid(),
    'image','hermes:s2','homeRoot','/srv/h','credentialBinding','cred'))$$),
  'company_rollout_held:app_review_hold', 'adoption plan refuses reviewer-created company even after ownership transfer');

-- ── 3. Decoupled Funding Initialization (Preserve Caps, Disabled Funding & Payer Stops) ──────
-- Create a brand-new non-held company via standard workspace create (zero wallet balance!).
select set_config('s2.fresh_company',
  atum.company_workspace_command_v11(
    '67300000-0000-4000-8000-000000000012'::uuid, 'create', null,
    jsonb_build_object('requestId', gen_random_uuid(), 'displayName', 'Fresh Zero Balance Co')
  )#>>'{company,id}', false);

select ok(exists (select 1 from atum_private.company_funding_policy where company = pg_temp.g('s2.fresh_company')),
  'new non-held company gets baseline funding policy decoupled from legacy pair insert');

select is(pg_temp.err(format('select atum.company_s2_adoption_funding_initialize(%L)',pg_temp.g('s2.fresh_company'))),
  'company_adoption_blocked:funding_defaults_unapproved','no invented daily spend authorization');
insert into atum_private.company_s2_funding_defaults
  (task_limit_micro_protons,company_daily_limit_micro_protons,requester_daily_limit_micro_protons,compute_seconds)
  values (1000,20000000,5000000,120);

-- Verify disabled funding, explicit caps, and payer stops are NEVER overridden.
select is(pg_temp.probe(
  format($$
    update atum_private.company_funding_policy
      set enabled = false, task_limit = 777, company_daily_limit_micro_protons = 3333,
          requester_daily_limit_micro_protons = null
      where company = %L::uuid;
    insert into atum_private.hermes_payer_stops(payer, reason) values (%L::uuid, 'owner_stop');
  $$, pg_temp.g('s2.fresh_company'), pg_temp.g('s2.fresh_company')),
  format($$
    select jsonb_build_object(
      'enabled', (r->>'enabled')::boolean,
      'payerStopped', (r->>'payerStopped')::boolean,
      'taskLimit', (r->>'taskLimit')::bigint,
      'compDaily', (r->>'companyDailyLimitMicroProtons')::bigint,
      'reqDaily', (r->>'requesterDailyLimitMicroProtons')::bigint,
      'bal', (r->>'walletBalanceMicroProtons')::bigint
    )::text
    from (select atum.company_s2_adoption_funding_initialize(%L::uuid) as r) x
  $$, pg_temp.g('s2.fresh_company')))::jsonb,
  '{"bal": 0, "compDaily": 3333, "enabled": false, "payerStopped": true, "reqDaily": 3333, "taskLimit": 777}'::jsonb,
  'funding init preserves disabled funding, payer stop, explicit caps, bounds missing requester cap by explicit company cap, and creates zero credit');

-- Initialize missing bounded caps on fresh zero-balance company (enabled=true, balance=0).
select set_config('s2.fresh_fund', atum.company_s2_adoption_funding_initialize(pg_temp.g('s2.fresh_company'))::text, false);
select is((current_setting('s2.fresh_fund')::jsonb->>'initialized')::boolean, true,
  'fresh company funding caps initialized from approved bounded defaults');
select is((current_setting('s2.fresh_fund')::jsonb->>'walletBalanceMicroProtons')::bigint, 0::bigint,
  'funding initialization creates zero ledger credit on new zero-balance company');
select ok((current_setting('s2.fresh_fund')::jsonb->>'companyDailyLimitMicroProtons')::bigint > 0
  and (current_setting('s2.fresh_fund')::jsonb->>'requesterDailyLimitMicroProtons')::bigint > 0,
  'bounded daily caps are populated on fresh company');

-- ── 4. Fresh Signup Adoption (Zero-Balance Company, Empty History, Atomic Serving Switch) ────
-- Wire fresh company's bound identity, trusted enrollment, active public default room, and S2 policy.
select set_config('s2.fresh_channel', (
  select id::text from atum_private.company_channels
  where company = pg_temp.g('s2.fresh_company') and system_key = 'default'
), false);
update atum_private.company_channels set state = 'active' where company = pg_temp.g('s2.fresh_company');

do $$
declare j atum_private.company_ai_identity_jobs;
begin
  select * into strict j from atum_private.company_ai_identity_jobs where company = pg_temp.g('s2.fresh_company');
  insert into atum.matrix_agents(owner, principal, issuer, mas_user, matrix_user)
    values (j.company, j.agent, 'https://company-host.invalid', 'FRESHCOS673', '@freshcos673:company-host.invalid');
  insert into atum.matrix_executors(id, owner, device, operation_id, state, agent, kind)
    values (j.executor, j.company, j.device, gen_random_uuid(), 'active', j.agent, 'company_ai');
  insert into atum_private.company_ai_agents(company, agent, executor, state)
    values (j.company, j.agent, j.executor, 'ready');
  insert into atum_private.cloud_enrollments(id, owner, agent, kind, executor, controller, request_id, request_hash, disclosure_version, state, trust)
    values (j.enrollment, j.company, j.agent, 'company_ai', j.executor, pg_temp.g('d0.controller'), gen_random_uuid(), repeat('a', 64), 1, 'active', 'trusted');
  update atum_private.company_ai_identity_jobs set state = 'bound', controller = pg_temp.g('d0.controller') where company = j.company;
  perform set_config('s2.fresh_agent', j.agent::text, false);
  perform set_config('s2.fresh_executor', j.executor::text, false);
end $$;

update atum_private.company_channel_rooms room set
  create_attempted = true,
  room = '!fresh-' || replace(room.channel::text, '-', '') || ':company-host.invalid',
  room_digest = repeat('a', 64),
  policy_witness = repeat('b', 64),
  reconciled_authority_generation = w.generation,
  reconciled_channel_generation = ch.generation,
  reconciled_manager_epoch = (select assignment_epoch from atum_private.company_channel_manager where singleton),
  reconciled_channel_state = 'active',
  reconciled_members = atum_private.company_channel_expected_members(room.company, room.channel),
  reconciled_exclusions = atum_private.company_channel_expected_exclusions(room.company, room.channel)
from atum_private.company_workspaces w, atum_private.company_channels ch
where room.company = pg_temp.g('s2.fresh_company') and w.principal = room.company and ch.company = room.company and ch.id = room.channel;

-- Register a dedicated S2 host with capacity = 2.
select set_config('s2.host_comp', gen_random_uuid()::text, false);
select set_config('s2.host_inc', gen_random_uuid()::text, false);
select atum.agent_runtime_host_register(pg_temp.g('s2.host_comp'), pg_temp.g('s2.host_inc'), repeat('f', 64));

insert into atum_private.company_s2_policy(company, shared, retention, model_alias)
  values (pg_temp.g('s2.fresh_company'), true, 'retain_in_place', 'nguyet-thuc');

-- Controller bearer validation must be scoped to the same company, even for reads.
select set_config('s2.other_controller',gen_random_uuid()::text,false);
insert into atum_private.cloud_controllers(id) values (pg_temp.g('s2.other_controller'));
insert into atum_private.cloud_controller_credentials(controller,digest)
  values (pg_temp.g('s2.other_controller'),repeat('b',64));
select is(atum.company_s2_adoption_controller(pg_temp.g('d0.controller'),repeat('c',64),
  'company_s2_adoption_status',jsonb_build_object('p_company',pg_temp.g('s2.fresh_company')))->>'state',
  'unplanned','bound controller can read its own company status');
select is(pg_temp.err(format($$select atum.company_s2_adoption_controller(%L,repeat('b',64),%L,
  jsonb_build_object('p_company',%L,'p_agent',%L))$$,pg_temp.g('s2.other_controller'),op,
  pg_temp.g('s2.fresh_company'),pg_temp.g('s2.fresh_agent'))),'matrix_denied',
  'valid unrelated controller denied '||op)
from unnest(array['company_s2_adoption_status','company_s2_adoption_freeze','company_s2_adoption_funding_initialize',
  'company_runtime_cutover_legacy_revoking']) op;
select is(pg_temp.err(format($$select atum.company_s2_adoption_controller(%L,repeat('c',64),'company_s2_adoption_status',
  jsonb_build_object('p_company',%L,'p_agent',%L))$$,pg_temp.g('d0.controller'),
  pg_temp.g('s2.fresh_company'),pg_temp.g('d0.agent'))),'matrix_denied','bound controller cannot mix scopes');

-- Plan before host capacity is registered -> detects mode='fresh' and reports host_capacity_exhausted blocker.
select set_config('s2.fresh_plan1', atum.company_s2_adoption_plan(
  pg_temp.g('s2.fresh_company'), pg_temp.g('s2.fresh_agent'),
  jsonb_build_object(
    'schemaVersion', 1, 'startedBy', 'ops:s2-fresh',
    'computer', pg_temp.g('s2.host_comp'), 'incarnation', pg_temp.g('s2.host_inc'),
    'image', 'hermes:s2', 'homeRoot', '/srv/hermes/fresh', 'credentialBinding', 'cred-fresh-1'
  )
)::text, false);

select is(current_setting('s2.fresh_plan1')::jsonb->>'mode', 'fresh',
  'empty new company is authoritatively classified as fresh mode');
select ok((current_setting('s2.fresh_plan1')::jsonb#>'{inventory,blockers}') @> '["host_capacity_exhausted"]'::jsonb,
  'host capacity must be explicitly configured before freeze');
select is(pg_temp.err(format('select atum.company_s2_adoption_freeze(%L::uuid, %L::uuid)',
  pg_temp.g('s2.fresh_company'), pg_temp.g('s2.fresh_agent'))),
  'company_adoption_blocked:host_capacity_exhausted',
  'freeze refuses placement when host capacity is missing/exhausted');

-- Configure host capacity = 2 slots.
select is((atum.company_s2_host_capacity_set(pg_temp.g('s2.host_comp'), pg_temp.g('s2.host_inc'), 2)->>'availableSlots')::int, 2,
  'host capacity registered with 2 available slots');

-- Freeze fresh company (idempotent replay works too).
select is(atum.company_s2_adoption_freeze(pg_temp.g('s2.fresh_company'), pg_temp.g('s2.fresh_agent'))->>'state', 'freezing',
  'fresh adoption enters freezing state');
select is(atum.company_s2_adoption_freeze(pg_temp.g('s2.fresh_company'), pg_temp.g('s2.fresh_agent'))->>'state', 'freezing',
  'freeze is idempotently resumable');

-- While frozen: legacy ensure, legacy lease, legacy channel welcome publish MUST fail closed!
select is(pg_temp.err(format($$select atum.company_private_cos_ensure(%L::uuid, %L::uuid,
  jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),'action','ensure','trigger','dm_open'))$$,
  '67300000-0000-4000-8000-000000000012'::uuid, pg_temp.g('s2.fresh_company'))),
  'company_adoption_legacy_frozen:legacy_pair_provisioning_frozen',
  'legacy private CoS ensure is frozen during adoption');
select is(pg_temp.err(format($$update atum_private.company_onboarding_welcomes
  set state = 'published', published_event = '$bad', published_at = clock_timestamp()
  where company = %L::uuid$$, pg_temp.g('s2.fresh_company'))),
  'company_adoption_legacy_frozen:legacy_welcome_frozen',
  'legacy channel welcome publication is frozen during adoption');

select is(pg_temp.err(format($$insert into atum_private.s2_company_turn_receipts(payer,agent,room,event,source,amount)
  values (%L,%L,'!pilot:test','$event','{}',0)$$,pg_temp.g('s2.fresh_company'),pg_temp.g('s2.fresh_agent'))),
  'company_adoption_legacy_frozen','pilot receipts cannot race the fresh switch');
select is(atum_private.company_onboarding_welcome_ready(pg_temp.g('s2.fresh_company')),false,
  'a pending welcome cannot be claimed during the freeze');

-- Test safe ABORT-BEFORE-SWITCH inside a probe (lifts freeze, restores controller desired=running).
select is(pg_temp.probe(
  format($$select atum.company_s2_adoption_abort(%L::uuid, %L::uuid, 'pre_switch_abort')$$,
    pg_temp.g('s2.fresh_company'), pg_temp.g('s2.fresh_agent')),
  format($$
    select (select state from atum_private.company_s2_adoptions where company = %L::uuid)
      || ':' || (select desired from atum_private.agent_runtime where agent = %L::uuid)
      || ':' || (select atum_private.company_s2_legacy_frozen(%L::uuid)::text)
  $$, pg_temp.g('s2.fresh_company'), pg_temp.g('s2.fresh_agent'), pg_temp.g('s2.fresh_company'))),
  'aborted:running:false',
  'before switch, abort safely restores controller runtime and lifts legacy freeze');

-- Drain -> begin_switch (requires verified ratelimit override receipt!).
select is(atum.company_s2_adoption_drain(pg_temp.g('s2.fresh_company'), pg_temp.g('s2.fresh_agent'))->>'state', 'drained',
  'fresh company drains cleanly');
select is(pg_temp.err(format('select atum.company_s2_adoption_begin_switch(%L::uuid, %L::uuid)',
  pg_temp.g('s2.fresh_company'), pg_temp.g('s2.fresh_agent'))),
  'runtime_ratelimit_pending',
  'begin_switch refuses without verified rate-limit override receipt');

-- Record verified rate-limit override receipt, then begin_switch.
update atum_private.agent_runtime r
  set ratelimit_override_receipt = jsonb_build_object(
    'matrix_user', a.matrix_user,
    'override', jsonb_build_object('messages_per_second', 0, 'burst_count', 0),
    'cleanup', 'complete'
  )
  from atum.matrix_agents a
  where r.agent = a.principal and r.agent = pg_temp.g('s2.fresh_agent');

select is(atum.company_s2_adoption_begin_switch(pg_temp.g('s2.fresh_company'), pg_temp.g('s2.fresh_agent'))->>'state', 'switching',
  'fresh company begins move handover once rate-limit override is verified');

-- Commit switch refuses missing MAS revoke readback evidence.
select is(pg_temp.err(format($$select atum.company_s2_adoption_commit_switch(%L::uuid, %L::uuid,
  '{"evidenceId":"ev-bad","drained":true,"stopped":true,"credentialsRevoked":true,"storageFenced":true,"freshHomeVerified":true,"legacyHomeEmptyVerified":true}')$$,
  pg_temp.g('s2.fresh_company'), pg_temp.g('s2.fresh_agent'))),
  'company_fresh_evidence_required',
  'fresh commit_switch refuses missing MAS revocation readback evidence');

select is(pg_temp.probe(format('update atum_private.company_funding_policy set enabled=false where company=%L',
  pg_temp.g('s2.fresh_company')),format($$select atum.company_s2_adoption_commit_switch(%L,%L,'{"evidenceId":"stale"}')$$,
  pg_temp.g('s2.fresh_company'),pg_temp.g('s2.fresh_agent'))),'ERR:company_adoption_blocked:funding_unavailable',
  'a funding stop between begin and commit wins');

-- Commit switch succeeds atomically on zero-balance fresh company!
select set_config('s2.fresh_done', atum.company_s2_adoption_commit_switch(
  pg_temp.g('s2.fresh_company'), pg_temp.g('s2.fresh_agent'),
  '{"evidenceId":"ev-fresh-ok","drained":true,"stopped":true,"credentialsRevoked":true,"storageFenced":true,"freshHomeVerified":true,"legacyHomeEmptyVerified":true,"oldMasSessionRevokeReadbackVerified":true}'::jsonb
)::text, false);

select is(current_setting('s2.fresh_done')::jsonb->>'state', 'adopted',
  'zero-balance fresh company completes atomic single-authority switch into adopted');
select is(current_setting('s2.fresh_done')::jsonb->>'cutoverState', 'serving',
  'fresh commit_switch atomically establishes S2 serving cutover record');
select is((current_setting('s2.fresh_done')::jsonb->>'manifestAdmitted')::boolean, true,
  'fresh commit_switch admits multi-room manifest in same transaction');
select is((select state from atum_private.company_onboarding_welcomes where company = pg_temp.g('s2.fresh_company')), 'suppressed',
  'pending legacy channel welcome is suppressed (never fabricated published)');
select is((select count(*)::int from atum_private.company_private_cos_pairs
  where company = pg_temp.g('s2.fresh_company') and state in ('uncreated', 'preparing', 'ready')), 0,
  'zero live legacy cos_pairs remain on adopted fresh company');
select is((select count(*)::int from atum_private.company_agent_room_incarnations
  where company = pg_temp.g('s2.fresh_company')), 1,
  'fresh DM incarnation minted in company_agent_room_incarnations for owner');

-- Idempotent replay & conflict check on commit_switch.
select is(atum.company_s2_adoption_commit_switch(
  pg_temp.g('s2.fresh_company'), pg_temp.g('s2.fresh_agent'),
  '{"evidenceId":"ev-fresh-ok","drained":true,"stopped":true,"credentialsRevoked":true,"storageFenced":true,"freshHomeVerified":true,"legacyHomeEmptyVerified":true,"oldMasSessionRevokeReadbackVerified":true}'::jsonb
)->>'state', 'adopted', 'commit_switch replays idempotently with same evidenceId');
select is(pg_temp.err(format($$select atum.company_s2_adoption_commit_switch(%L::uuid, %L::uuid,
  '{"evidenceId":"ev-fresh-conflict","drained":true,"stopped":true,"credentialsRevoked":true,"storageFenced":true,"freshHomeVerified":true,"legacyHomeEmptyVerified":true,"oldMasSessionRevokeReadbackVerified":true}')$$,
  pg_temp.g('s2.fresh_company'), pg_temp.g('s2.fresh_agent'))),
  'matrix_request_conflict', 'commit_switch rejects conflicting evidenceId with PT409');

select is(pg_temp.err(format($$select atum.company_s2_adoption_commit_switch(%L,%L,'{"evidenceId":"ev-fresh-ok"}')$$,
  pg_temp.g('s2.fresh_company'),pg_temp.g('s2.fresh_agent'))),'matrix_request_conflict',
  'an evidence ID alone cannot replay a different fence');

-- Owner of adopted zero-balance fresh company uses S1/S2 DM ensure & profile with ZERO legacy pairs!
select is(atum.company_private_cos_read('67300000-0000-4000-8000-000000000012'::uuid, pg_temp.g('s2.fresh_company'))->>'state', 'uncreated',
  'adopted fresh company owner GET /private-cos returns frozen uncreated shape');
select is(atum.company_private_cos_ensure('67300000-0000-4000-8000-000000000012'::uuid, pg_temp.g('s2.fresh_company'),
  jsonb_build_object('schemaVersion', 1, 'requestId', gen_random_uuid(), 'action', 'ensure', 'trigger', 'dm_open'))->>'state', 'preparing',
  'adopted fresh company owner POST /private-cos/ensure succeeds via company_agent_rooms');
select is(atum.company_private_cos_profile_read('67300000-0000-4000-8000-000000000012'::uuid, pg_temp.g('s2.fresh_company'))->>'role', 'chief_of_staff',
  'adopted fresh company owner GET /private-cos/profile works without live legacy pair');

-- ── 5. After-Switch: Abort Refused; Fence & Repair Forward Preserves Single Authority ───────
select is(pg_temp.err(format($$select atum.company_s2_adoption_abort(%L::uuid, %L::uuid, 'cannot_revert')$$,
  pg_temp.g('s2.fresh_company'), pg_temp.g('s2.fresh_agent'))),
  'company_adoption_already_switched:fence_and_repair_forward',
  'after switch, abort is permanently refused (never rolls back to two writers)');

select is(atum.company_s2_adoption_fence_repair(
  pg_temp.g('s2.fresh_company'), pg_temp.g('s2.fresh_agent'), 'fence', 'host_health_degraded'
)->>'state', 'repair_required', 'after switch, fence transitions to repair_required');
select is((select desired from atum_private.agent_runtime where agent = pg_temp.g('s2.fresh_agent')), 'stopped',
  'fence stops Hermes runtime cleanly');
select ok(atum_private.company_s2_legacy_frozen(pg_temp.g('s2.fresh_company')),
  'legacy writers remain permanently fenced while in repair_required');
select is(atum.company_s2_adoption_fence_repair(
  pg_temp.g('s2.fresh_company'), pg_temp.g('s2.fresh_agent'), 'resume', 'host_repaired'
)->>'state', 'adopted', 'repair forward resumes back to adopted');
select is((select desired from atum_private.agent_runtime where agent = pg_temp.g('s2.fresh_agent')), 'running',
  'repair forward restores Hermes desired=running');

-- ── 6. Existing History-Bearing Company Adoption (Retained Cutover + Pair Retirement + Rejoin)
-- Reset d0.agent and d0.pair synthetic hermes rows from seed fixture back to controller
-- with committed legacy history + legacy sessions + lineage so d0.company exercises the
-- full retained cutover path!
delete from atum_private.agent_runtime_credentials where agent in (pg_temp.g('d0.agent'), pg_temp.g('d0.pair'));
delete from atum_private.agent_runtime where agent in (pg_temp.g('d0.agent'), pg_temp.g('d0.pair'));

select set_config('s2.d0_exec', (select executor::text from atum_private.company_ai_agents where agent = pg_temp.g('d0.agent')), false);
select set_config('s2.d0_pair_inc', (select membership_incarnation::text from atum_private.company_private_cos_bindings where agent = pg_temp.g('d0.pair')), false);
select set_config('s2.d0_pair_exec', (select executor::text from atum_private.company_private_cos_bindings where agent = pg_temp.g('d0.pair')), false);

-- Give d0.agent full legacy history + session + custody + lease generation + home placement.
insert into atum_private.cloud_agent_home(
  agent_principal, owner_principal, generation, manifest_key, manifest_sha256,
  size_bytes, image_digest, config_digest, quiesced, parent_generation, committed_lease_generation
) values (
  pg_temp.g('d0.agent'), pg_temp.g('d0.company'), 1, 'legacy-history-key', repeat('a', 64),
  128, 'sha256:' || repeat('b', 64), 'sha256:' || repeat('c', 64), true, 0, 1
);
update atum_private.company_ai_identity_jobs set state = 'bound', controller = pg_temp.g('d0.controller')
  where company = pg_temp.g('d0.company') and agent = pg_temp.g('d0.agent');
update atum.matrix_executors set session_id = 'D0LEGACYSESS', expires_at = clock_timestamp() + interval '1 hour'
  where id = pg_temp.g('s2.d0_exec');
insert into atum_private.company_ai_session_operations(executor, action, assignment_epoch, home_epoch, store_generation, state, session_id, expires_at)
  values (pg_temp.g('s2.d0_exec'), 'create', 1, 1, 1, 'committed', 'D0LEGACYSESS', clock_timestamp() + interval '1 hour');
insert into atum_private.cloud_lease_generations(agent, generation, selection_reason)
  values (pg_temp.g('d0.agent'), 1, 'only_eligible') on conflict (agent) do nothing;
insert into atum_private.agent_home_placements(home_id, owner_principal, agent_principal, location_kind, home_epoch, placement_revision, selected_generation, rollback_floor_generation)
  values (gen_random_uuid(), pg_temp.g('d0.company'), pg_temp.g('d0.agent'), 'cloud', 1, 1, 1, 1);
insert into atum_private.company_ai_custody(executor, assignment_epoch, home_epoch, store_generation, generation, sealed_ciphertext)
  values (pg_temp.g('s2.d0_exec'), 1, 1, 1, 1, 'sealed-legacy-custody');
update atum_private.company_onboarding_welcomes set state = 'published', published_event = '$d0welcome', published_at = clock_timestamp()
  where company = pg_temp.g('d0.company') and state = 'pending';

-- Give d0.pair a historical settled run (with reservation) AND an active legacy session so we prove
-- old receipts stay readable AND teardown/purge through _work & _controller stay intact!
select ledger._topup(pg_temp.g('d0.company'), 500000, 'd0 retained wallet', 'd0-retained-wallet',
  atum_private.company_ledger_accounts(pg_temp.g('d0.company')));
update atum_private.company_funding_policy
  set enabled = true, task_limit = 1000, company_daily_limit_micro_protons = 20000,
      requester_daily_limit_micro_protons = 10000
  where company = pg_temp.g('d0.company');
update atum.matrix_executors set state = 'active', session_id = 'D0PAIRSESS', expires_at = clock_timestamp() + interval '1 hour'
  where id = pg_temp.g('s2.d0_pair_exec');

do $$
declare
  v_qseq bigint;
  v_task uuid := gen_random_uuid();
  v_hold uuid;
  v_res uuid := gen_random_uuid();
  v_adm uuid := gen_random_uuid();
begin
  insert into atum_private.cloud_agent_queue(owner_principal, agent_principal, source, room_id, event_id, request_hash, origin_kind, sender_device, state, terminal_reason)
    values (pg_temp.g('d0.company'), pg_temp.g('d0.pair'), 'matrix', '!d0pair:company-host.invalid', '$oldpairev', repeat('e', 64), 'other', 'COMPANY_PRIVATE_COS', 'done', 'answered')
    returning seq into v_qseq;
  v_hold := (ledger._hold(pg_temp.g('d0.company'), 500, 'usage', 'old-pair-run:' || v_task::text,
    atum_private.company_ledger_accounts(pg_temp.g('d0.company')))->>'hold')::uuid;
  perform ledger.settle_usage(v_hold, 120::bigint, 'old-pair-settle:' || v_task::text);
  insert into atum_private.company_ai_runs(
    task, request_id, verified_hash, company, requester, requester_membership_epoch,
    thread_root, trigger_event, agent, assignment_epoch, queue_seq, authority_generation,
    channel_generation, source_generation, publication_scope_digest, scope_kind,
    membership_incarnation, private_executor, private_room, private_context_epoch,
    private_home_generation, private_profile_digest, state
  ) values (
    v_task, gen_random_uuid(), repeat('e', 64), pg_temp.g('d0.company'), pg_temp.g('d0.member'), 1,
    '$oldpairev', '$oldpairev', pg_temp.g('d0.pair'), 1, v_qseq, 1,
    1, 0, repeat('d', 64), 'company_private_cos',
    pg_temp.g('s2.d0_pair_inc'), pg_temp.g('s2.d0_pair_exec'), '!d0pair:company-host.invalid', 1,
    1, repeat('f', 64), 'published'
  );
  insert into atum_private.company_funding_reservations(
    id, company, funding_revision, ceiling, hold, scope_kind, requester, requester_membership_epoch,
    task, agent, authority_generation, channel_generation, source_generation, publication_scope_digest,
    model_ceiling, compute_seconds, cloud_admission_reservation, membership_incarnation, charged
  ) values (
    v_res, pg_temp.g('d0.company'), 1, 500, v_hold, 'company_private_cos', pg_temp.g('d0.member'), 1,
    v_task, pg_temp.g('d0.pair'), 1, 1, 0, repeat('d', 64),
    500, 120, v_adm, pg_temp.g('s2.d0_pair_inc'), 120
  );
  update atum_private.company_ai_runs set reservation = v_res where task = v_task;
  perform set_config('s2.old_pair_run', v_task::text, false);
end $$;

insert into atum_private.company_s2_policy(company, shared, retention, model_alias)
  values (pg_temp.g('d0.company'), true, 'retain_in_place', 'nguyet-thuc');

-- Plan on history-bearing d0.company -> authoritatively detects mode='retained'!
select set_config('s2.d0_plan', atum.company_s2_adoption_plan(
  pg_temp.g('d0.company'), pg_temp.g('d0.agent'),
  jsonb_build_object(
    'schemaVersion', 1, 'startedBy', 'ops:s2-retained',
    'computer', pg_temp.g('s2.host_comp'), 'incarnation', pg_temp.g('s2.host_inc'),
    'image', 'hermes:s2', 'homeRoot', '/srv/hermes/d0', 'credentialBinding', 'cred-d0-1'
  )
)::text, false);

select is(current_setting('s2.d0_plan')::jsonb->>'mode', 'retained',
  'history-bearing existing company is authoritatively classified as retained mode');

-- Add a live legacy lease on d0.pair BEFORE freeze so we prove drain blocks until lease expires!
insert into atum_private.company_ai_leases(executor, assignment_epoch, home_epoch, holder, token, generation, acquired_at, expires_at)
  values (pg_temp.g('s2.d0_pair_exec'), 1, 1, gen_random_uuid(), repeat('z', 32), 1, clock_timestamp(), clock_timestamp() + interval '60 seconds');

-- Freeze d0.company (prepares 0655 cutover + engages freeze triggers).
select is(atum.company_s2_adoption_freeze(pg_temp.g('d0.company'), pg_temp.g('d0.agent'))->>'state', 'freezing',
  'history-bearing company enters freezing state');

select is(pg_temp.err(format($$insert into atum_private.company_ai_leases
  (executor,assignment_epoch,home_epoch,holder,token,generation,acquired_at,expires_at)
  values (%L,1,1,gen_random_uuid(),repeat('q',32),1,clock_timestamp(),clock_timestamp()+interval '1 minute')$$,
  pg_temp.g('s2.d0_exec'))),'company_adoption_legacy_frozen:legacy_company_lease_frozen',
  'shared lease cannot be acquired behind the freeze');

-- Verify freeze triggers block new legacy lease & new legacy greeting!
select is(pg_temp.err(format($$update atum_private.company_private_cos_greetings
  set state = 'publishing' where membership_incarnation = %L::uuid$$, pg_temp.g('s2.d0_pair_inc'))),
  'company_adoption_legacy_frozen:legacy_pair_greeting_frozen',
  'legacy pair greeting publishing is frozen during adoption');

select is(pg_temp.err(format($$select atum.company_private_cos_identity_plan(%L,repeat('c',64),%L,
  jsonb_build_object('schemaVersion',1,'membershipIncarnation',%L))$$, pg_temp.g('d0.controller'),
  pg_temp.g('s2.d0_pair_exec'),pg_temp.g('s2.d0_pair_inc'))),'company_adoption_legacy_frozen',
  'a controller holding stale work cannot start provisioning');
select is(pg_temp.err(format($$select atum.company_private_cos_controller(%L,repeat('c',64),%L,'greeting',
  jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),'membershipIncarnation',%L))$$,
  pg_temp.g('d0.controller'),pg_temp.g('s2.d0_pair_exec'),pg_temp.g('s2.d0_pair_inc'))),
  'company_adoption_legacy_frozen','replayed greeting issuance is refused at the controller entry point');

-- Drain MUST refuse while the live legacy pair lease has not expired.
select is(pg_temp.err(format('select atum.company_s2_adoption_drain(%L::uuid, %L::uuid)',
  pg_temp.g('d0.company'), pg_temp.g('d0.agent'))),
  'company_adoption_drain_pending:live_legacy_lease',
  'drain refuses while a live legacy pair lease is active');

-- Expire the legacy lease (deleting expired lease is allowed), then drain succeeds!
delete from atum_private.company_ai_leases where executor = pg_temp.g('s2.d0_pair_exec');
select is(atum.company_s2_adoption_drain(pg_temp.g('d0.company'), pg_temp.g('d0.agent'))->>'state', 'drained',
  'drain succeeds once legacy leases & runs are quiescent');

-- Record rate-limit override receipt & ensure default-channel-only observation (for 0655 cutover_begin).
update atum_private.agent_runtime r
  set ratelimit_override_receipt = jsonb_build_object(
    'matrix_user', a.matrix_user,
    'override', jsonb_build_object('messages_per_second', 0, 'burst_count', 0),
    'cleanup', 'complete'
  )
  from atum.matrix_agents a
  where r.agent = a.principal and r.agent = pg_temp.g('d0.agent');
delete from atum_private.company_ai_service_observations
  where company = pg_temp.g('d0.company') and principal = pg_temp.g('d0.agent')
    and channel is distinct from pg_temp.g('d0.channel');

-- Begin switch -> 0655 legacy_revoking -> legacy_revoked -> commit_switch!
select is(atum.company_s2_adoption_begin_switch(pg_temp.g('d0.company'), pg_temp.g('d0.agent'))->>'state', 'switching',
  'retained company begins cutover move handover');
select is(atum.company_s2_adoption_controller(pg_temp.g('d0.controller'),repeat('c',64),
 'company_runtime_cutover_legacy_revoking',jsonb_build_object('p_company',pg_temp.g('d0.company'),
 'p_agent',pg_temp.g('d0.agent')))->>'state', 'session_revoking',
  'retained cutover transitions to session_revoking');
select is(atum.company_s2_adoption_controller(pg_temp.g('d0.controller'),repeat('c',64),
 'company_runtime_cutover_legacy_revoked',jsonb_build_object('p_company',pg_temp.g('d0.company'),
 'p_agent',pg_temp.g('d0.agent'),'p_evidence','{"sessionId":"D0LEGACYSESS","revokeReadbackVerified":true}'::jsonb)
)->>'state', 'session_revoked', 'retained cutover acknowledges verified MAS session revocation');

select set_config('s2.d0_digest', (select retained_digest from atum_private.company_runtime_cutovers where agent = pg_temp.g('d0.agent')), false);
-- Model a company that already finished 0655 before 0673 was installed. Reuse
-- that exact retained partition, never revoke the shared runtime a second time.
select is(pg_temp.probe($setup$
  select atum.company_runtime_cutover_finish(pg_temp.g('d0.company'),pg_temp.g('d0.agent'),
    jsonb_build_object('evidenceId','prior-retained','drained',true,'stopped',true,'credentialsRevoked',true,
      'storageFenced',true,'freshHomeVerified',true,'legacyHomeFencedVerified',true,
      'oldMasSessionRevokeReadbackVerified',true,'retainedDigest',current_setting('s2.d0_digest')));
  delete from atum_private.company_s2_adoptions where company=pg_temp.g('d0.company');
$setup$, $probe$
  select atum.company_s2_adoption_plan(pg_temp.g('d0.company'),pg_temp.g('d0.agent'),
    jsonb_build_object('schemaVersion',1,'startedBy','ops:prior','computer',pg_temp.g('s2.host_comp'),
      'incarnation',pg_temp.g('s2.host_inc'),'image','hermes:s2','homeRoot','/srv/hermes/d0','credentialBinding','cred-d0-1'));
  select atum.company_s2_adoption_freeze(pg_temp.g('d0.company'),pg_temp.g('d0.agent'));
  select atum.company_s2_adoption_drain(pg_temp.g('d0.company'),pg_temp.g('d0.agent'));
  select atum.company_s2_adoption_begin_switch(pg_temp.g('d0.company'),pg_temp.g('d0.agent'));
  select atum.company_s2_adoption_commit_switch(pg_temp.g('d0.company'),pg_temp.g('d0.agent'),
    (select manifest->'fence' from atum_private.agent_runtime where agent=pg_temp.g('d0.agent')))->>'state'
$probe$),'adopted','existing verified serving cutover adopts without a second placement or session');

select set_config('s2.d0_done', atum.company_s2_adoption_commit_switch(
  pg_temp.g('d0.company'), pg_temp.g('d0.agent'),
  jsonb_build_object(
    'evidenceId', 'ev-d0-retained-ok',
    'drained', true, 'stopped', true, 'credentialsRevoked', true, 'storageFenced', true,
    'freshHomeVerified', true, 'legacyHomeFencedVerified', true,
    'oldMasSessionRevokeReadbackVerified', true,
    'retainedDigest', current_setting('s2.d0_digest')
  )
)::text, false);

select is(current_setting('s2.d0_done')::jsonb->>'state', 'adopted',
  'history-bearing company completes single-authority switch into adopted');
select is(current_setting('s2.d0_done')::jsonb->>'cutoverState', 'serving',
  'retained cutover enters serving state');
select is((select state from atum_private.company_private_cos_pairs where membership_incarnation = pg_temp.g('s2.d0_pair_inc')), 'retired',
  'existing legacy private CoS pair is retired on switch');
select is((select state from atum.matrix_executors where id = pg_temp.g('s2.d0_pair_exec')), 'revoking',
  'retired legacy pair executor enters revoking state');
select is((select count(*)::int from atum_private.company_s2_adoption_pair_retirements where company = pg_temp.g('d0.company')), 2,
  'durable pair retirement receipts recorded for both retired legacy pairs (owner + member)');

-- Active member STILL reads old run receipt after adoption retired their legacy pair!
select is(atum.company_private_cos_receipt(pg_temp.g('d0.member'), pg_temp.g('d0.company'), pg_temp.g('s2.old_pair_run'))->>'state', 'settled',
  'active member can still read historical legacy run receipt after adoption retired the pair');

-- Preserved _work teardown & teardown_plan/complete on retired legacy pair!
select ok(exists (
  select 1 from jsonb_array_elements(
    atum.company_private_cos_work(pg_temp.g('d0.controller'), repeat('c', 64), null)->'teardown'
  ) td where td->>'membershipIncarnation' = pg_temp.g('s2.d0_pair_inc')::text
), 'company_private_cos_work still surfaces retired legacy pair for teardown');

select is(atum.company_private_cos_teardown_plan(
  pg_temp.g('d0.controller'), repeat('c', 64), pg_temp.g('s2.d0_pair_exec'),
  jsonb_build_object('schemaVersion', 1, 'membershipIncarnation', pg_temp.g('s2.d0_pair_inc'))
)->>'state', 'revoking', 'teardown_plan works cleanly on adoption-retired pair');

select is(atum.company_private_cos_teardown_complete(
  pg_temp.g('d0.controller'), repeat('c', 64), pg_temp.g('s2.d0_pair_exec'),
  jsonb_build_object('schemaVersion', 1, 'membershipIncarnation', pg_temp.g('s2.d0_pair_inc'), 'sessionId', 'D0PAIRSESS')
)->>'state', 'complete', 'teardown_complete revokes session/executor and completes teardown');

select is((atum.company_s2_adoption_retire_pairs(pg_temp.g('d0.company'), pg_temp.g('d0.agent'))->>'teardownPending')::int, 0,
  'retire_pairs synchronizes teardown completion receipts cleanly');

-- Preserved _work purge path when 30-day hold elapses (M0404/M0586)!
select is(pg_temp.probe(
  format($$update atum_private.company_private_cos_pairs
    set retired_at = statement_timestamp() - interval '31 days',
        purge_at = statement_timestamp() - interval '1 day'
    where membership_incarnation = %L::uuid$$, pg_temp.g('s2.d0_pair_inc')),
  format($$select exists (
    select 1 from jsonb_array_elements(
      atum.company_private_cos_work(%L::uuid, repeat('c', 64), null)->'purge'
    ) pr where pr->>'membershipIncarnation' = %L
  )::text$$, pg_temp.g('d0.controller'), pg_temp.g('s2.d0_pair_inc')::text)),
  'true', 'company_private_cos_work still surfaces adoption-retired pair for purge once due');

-- ── 7. Departure, Rejoin & Held Reviewer Joining Already-Adopted Company ─────────────────────
-- Record pair count before rejoin.
select set_config('s2.pairs_before_rejoin', (
  select count(*)::text from atum_private.company_private_cos_pairs where company = pg_temp.g('d0.company')
), false);

select is(atum.company_private_cos_profile_write(pg_temp.g('d0.member'),pg_temp.g('d0.company'),
  jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),'expectedRevision',1,
    'membershipIncarnation',(select membership_incarnation from atum_private.company_agent_room_incarnations
      where company=pg_temp.g('d0.company') and member=pg_temp.g('d0.member') and admission_epoch=1),
    'memberNotes','private departure canary'))->>'memberNotes','private departure canary',
    'private profile write is scoped to current incarnation');

-- Member leaves then rejoins with admission_epoch = 2.
update atum_private.company_memberships set state = 'removed'
  where company = pg_temp.g('d0.company') and member = pg_temp.g('d0.member');
update atum_private.company_memberships set state = 'active', admission_epoch = 2
  where company = pg_temp.g('d0.company') and member = pg_temp.g('d0.member');

select is((select count(*)::int from atum_private.company_private_cos_pairs where company = pg_temp.g('d0.company')),
  current_setting('s2.pairs_before_rejoin')::int,
  'rejoin on adopted company mints ZERO new rows in legacy company_private_cos_pairs');

select ok(exists (select 1 from atum_private.company_agent_room_incarnations
  where company = pg_temp.g('d0.company') and member = pg_temp.g('d0.member') and admission_epoch = 2),
  'rejoin on adopted company mints fresh incarnation in company_agent_room_incarnations');

select ok(not exists (select from atum_private.company_agent_room_incarnations i
  where i.company=pg_temp.g('d0.company') and i.member=pg_temp.g('d0.member')
  and (i.member_notes<>'' or exists(select from atum_private.company_cos_profile_requests q
    where q.incarnation=i.membership_incarnation))),'old profile and replay notes removed on departure');

select set_config('s2.rejoin_ensure', atum.company_private_cos_ensure(
  pg_temp.g('d0.member'), pg_temp.g('d0.company'),
  jsonb_build_object('schemaVersion', 1, 'requestId', gen_random_uuid(), 'action', 'ensure', 'trigger', 'dm_open')
)::text, false);
select is(current_setting('s2.rejoin_ensure')::jsonb->>'state', 'preparing',
  'rejoined member POST /private-cos/ensure succeeds on shared bot with fresh incarnation');
select ok((current_setting('s2.rejoin_ensure')::jsonb#>>'{pair,membershipIncarnation}')::uuid <> pg_temp.g('s2.d0_pair_inc'),
  'rejoined member receives brand-new membershipIncarnation distinct from retired legacy pair');

-- App Review principal c1c00002 joins already-adopted d0.company -> keeps predecessor pair!
insert into atum_private.company_memberships(company, member, role, state, invited_by, accepted_at, admission_epoch)
  values (pg_temp.g('d0.company'), 'c1c00002-0000-4000-8000-000000000001'::uuid, 'member', 'active', pg_temp.g('d0.owner'), clock_timestamp(), 1);
select ok(exists (select 1 from atum_private.company_private_cos_pairs
  where company = pg_temp.g('d0.company') and member = 'c1c00002-0000-4000-8000-000000000001'::uuid and state = 'uncreated'),
  'held reviewer c1c00002 joining adopted company still gets predecessor legacy pair without rolling company back');
select ok(not exists (select 1 from atum_private.company_agent_room_incarnations
  where company = pg_temp.g('d0.company') and member = 'c1c00002-0000-4000-8000-000000000001'::uuid),
  'held reviewer c1c00002 is excluded from S2 incarnation minting');

-- ── 8. Negative Client-Trust, Extra-Keys, Forged-Controller & Cross-Company Checks ───────────
select is(pg_temp.err(format($$select atum.company_s2_adoption_controller_verify(%L::uuid, repeat('0', 64))$$, pg_temp.g('d0.controller'))),
  'matrix_denied', 'forged controller credential digest is rejected');
select ok(atum.company_s2_adoption_controller_verify(pg_temp.g('d0.controller'), repeat('c', 64)),
  'valid controller credential digest verifies cleanly');
select is(pg_temp.err(format($$select atum.company_s2_adoption_plan(%L::uuid, %L::uuid,
  jsonb_build_object('schemaVersion',1,'startedBy','ops','computer',%L,'incarnation',%L,
    'image','h','homeRoot','/h','credentialBinding','c','extraKey',1))$$,
  pg_temp.g('d0.company'), pg_temp.g('d0.agent'), pg_temp.g('s2.host_comp'), pg_temp.g('s2.host_inc'))),
  'matrix_invalid', 'adoption plan rejects extra JSON keys');
select is(pg_temp.err(format($$select atum.company_s2_adoption_plan(%L::uuid, %L::uuid,
  jsonb_build_object('schemaVersion',1,'startedBy','ops','computer',%L,'incarnation',%L,
    'image','h','homeRoot','/h','credentialBinding','c'))$$,
  pg_temp.g('d0.company'), pg_temp.g('s2.fresh_agent'), pg_temp.g('s2.host_comp'), pg_temp.g('s2.host_inc'))),
  'matrix_not_found', 'cross-company (company A, agent B) pairing is rejected');
select is(pg_temp.err(format($$select atum.company_s2_host_capacity_set(gen_random_uuid(), gen_random_uuid(), 5)$$)),
  'runtime_host_denied', 'unregistered host cannot be assigned capacity');

select * from finish();
rollback;
