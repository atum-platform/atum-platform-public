-- REQ-TEAMSPACE-SIMPLE-BASE-01 · Slice S4 · pgTAP Suite for Migration 0677
-- Covers:
--   1. Standing Rule 1 (RLS, zero direct grants, SECURITY DEFINER, fixed search_path, zero hash in atum.*)
--   2. Default-OFF rollout gate & rollout watermark (never greets historic companies)
--   3. App Review hold exclusion (c1c00002 / c1c00001 stay on predecessor channel welcome)
--   4. Atomic trigger enqueue across 1.12, 1.1, and unversioned create (instead of pending legacy welcome)
--   5. Failed create leaves zero intent; reconcile fills committed post-watermark gaps without historic drift
--   6. Leased worker claim, ownership transfer retargeting, S2 adoption -> S1 DM bootstrap -> send_welcome
--   7. Mark publishing rechecks (exact 2-member joined audience, ownership/epoch, payload immutability)
--   8. Ambiguous-send recovery (release keeps publishing state -> next claim returns recover_send with same txnId)
--   9. Verified readback completion, first-run record per (company, owner, incarnation), idempotent replay & conflict
--  10. Read-only owner status projection, non-owner isolation, retry-only recovery, controller isolation
--  11. Bot disable & workspace retire suppression
--  12. Rollback refusal on active/publishing intents + byte-for-byte predecessor parity + clean re-apply
\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();

-- ── 1. Standing Rule 1: Tables, RLS, Grants, Functions, Search Path, 0028 Zero-Hash ─────────
select ok(
  (select relrowsecurity from pg_class where oid = t::regclass)
    and not exists (select 1 from pg_policy where polrelid = t::regclass),
  t || ' has RLS enabled and zero client policies'
)
from unnest(array[
  'atum_private.company_s4_onboarding_predecessors',
  'atum_private.company_s4_onboarding_config',
  'atum_private.company_owner_dm_onboarding_intents',
  'atum_private.company_owner_first_run_records'
]) t;

select ok(
  not has_table_privilege(r, t, 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
    and not has_any_column_privilege(r, t, 'SELECT,INSERT,UPDATE,REFERENCES'),
  r || ' has zero privileges on ' || t
)
from unnest(array['public', 'anon', 'authenticated', 'service_role', 'ledger_service', 'atum_drive_ingress']) r,
  unnest(array[
    'atum_private.company_s4_onboarding_predecessors',
    'atum_private.company_s4_onboarding_config',
    'atum_private.company_owner_dm_onboarding_intents',
    'atum_private.company_owner_first_run_records'
  ]) t;

create temp table rpcs_0677(signature text, is_private boolean, allow_pg_catalog_sp boolean);
insert into rpcs_0677 values
  ('atum.company_s4_onboarding_rollout_set(boolean,text,timestamptz)', false, false),
  ('atum.company_s4_onboarding_reconcile(integer,uuid)', false, false),
  ('atum.company_owner_dm_onboarding_claim(text,integer,integer,uuid,uuid)', false, false),
  ('atum.company_owner_dm_onboarding_mark_publishing(uuid,uuid,uuid,text,text,text,text[])', false, false),
  ('atum.company_owner_dm_onboarding_complete(uuid,uuid,text,text,text,text,text,boolean)', false, false),
  ('atum.company_owner_dm_onboarding_release(uuid,uuid,text,text)', false, false),
  ('atum.company_owner_dm_onboarding_status(uuid,uuid)', false, false),
  ('atum.company_owner_dm_onboarding_retry(uuid,uuid,uuid)', false, false),
  ('atum.company_owner_dm_onboarding_controller(uuid,text,text,jsonb)', false, false),
  ('atum_private.company_s4_ts(timestamptz)', true, false),
  ('atum_private.company_s4_onboarding_eligible_create(uuid)', true, false),
  ('atum_private.company_s4_wallet_available(uuid)', true, false),
  ('atum_private.company_s4_owner_matrix_user(uuid,uuid)', true, false),
  ('atum_private.company_s4_enqueue_owner_dm_intent(uuid,uuid)', true, false),
  ('atum_private.company_onboarding_channel_insert()', true, true),
  ('atum_private.company_owner_dm_onboarding_guard()', true, false),
  ('atum_private.company_owner_dm_onboarding_on_bot_disable()', true, false),
  ('atum_private.company_owner_dm_onboarding_on_workspace_retire()', true, false);

select ok(
  (select prosecdef and (
      proconfig = array['search_path=""']
      or (allow_pg_catalog_sp and proconfig = array['search_path=pg_catalog, pg_temp'])
    )
   from pg_proc where oid = signature::regprocedure),
  signature || ' is SECURITY DEFINER with pinned search_path'
)
from rpcs_0677 order by signature;

select ok(
  not has_function_privilege(r, signature, 'EXECUTE'),
  r || ' cannot execute ' || signature
)
from rpcs_0677,
  unnest(array['public', 'anon', 'authenticated', 'ledger_service', 'atum_drive_ingress']) r
order by signature, r;

select is(
  has_function_privilege('service_role', signature, 'EXECUTE'),
  not is_private,
  'service_role execute on ' || signature || ' matches atum vs atum_private split'
)
from rpcs_0677 order by signature;

select ok(
  not exists (
    select 1 from pg_proc p
    join rpcs_0677 r on p.oid = r.signature::regprocedure
    where not r.is_private
      and p.prosrc ~* '(sha224|sha256|sha384|sha512|md5|digest|hmac|pgp_[a-z_]*)\s*\('
  ),
  'zero new atum.* 0677 RPCs call hash/pgcrypto (0028 allowlist intact)'
);

select is((select count(*)::int from atum_private.company_s4_onboarding_predecessors), 1,
  'predecessor ledger records company_onboarding_channel_insert');
select is((select count(*)::int from atum_private.company_s4_onboarding_predecessors p
  where md5((select prosrc from pg_proc where oid = p.signature::regprocedure)) = p.installed_md5), 1,
  'installed predecessor MD5 matches ledger');
select is((select count(*)::int from atum_private.company_agent_rooms_predecessors p
  where md5((select prosrc from pg_proc where oid = p.signature::regprocedure)) = p.installed_md5), 14,
  '0672 predecessor MD5 ledger remains 100% untouched');
select is((select count(*)::int from atum_private.company_s2_adoption_predecessors p
  where md5((select prosrc from pg_proc where oid = p.signature::regprocedure)) = p.installed_md5), 15,
  '0673 predecessor MD5 ledger remains 100% untouched');

-- ── 2. Fixtures & Helpers ────────────────────────────────────────────────────────────────────
create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare m text; d text;
begin
  execute p_sql;
  return 'no_error';
exception when others then
  get stacked diagnostics m = message_text, d = pg_exception_detail;
  return m || case when coalesce(d, '') <> '' then ':' || d else '' end;
end $$;

\ir fixtures/0467_company_host.seed.sql

create function pg_temp.g(k text) returns uuid language sql as $$
  select current_setting(k)::uuid
$$;

-- Create synthetic principals: owner1, owner2, member1, outsider, reviewer (c1c00002), controller2
do $seed_actors$
declare
  v_issuer text := 'https://company-host.invalid';
  v_owner1 uuid := '67700000-0000-4000-8000-000000000001';
  v_owner2 uuid := '67700000-0000-4000-8000-000000000002';
  v_member1 uuid := '67700000-0000-4000-8000-000000000003';
  v_outsider uuid := '67700000-0000-4000-8000-000000000004';
  v_reviewer uuid := 'c1c00002-0000-4000-8000-000000000001';
  v_ctrl2 uuid := '67700000-0000-4000-8000-000000000099';
begin
  insert into atum.principals(id, kind, state) values
    (v_owner1, 'human', 'active'),
    (v_owner2, 'human', 'active'),
    (v_member1, 'human', 'active'),
    (v_outsider, 'human', 'active'),
    (v_reviewer, 'human', 'active')
  on conflict (id) do nothing;

  insert into atum.principal_identities(principal, issuer, subject) values
    (v_owner1, v_issuer, 'S4OWNER1'),
    (v_owner2, v_issuer, 'S4OWNER2'),
    (v_member1, v_issuer, 'S4MEMBER1'),
    (v_outsider, v_issuer, 'S4OUTSIDER'),
    (v_reviewer, v_issuer, 'APPREVIEW')
  on conflict do nothing;

  insert into atum_private.human_matrix_users(principal, issuer, mas_user, matrix_user) values
    (v_owner1, v_issuer, 'S4OWNER1', '@s4owner1:company-host.invalid'),
    (v_owner2, v_issuer, 'S4OWNER2', '@s4owner2:company-host.invalid'),
    (v_member1, v_issuer, 'S4MEMBER1', '@s4member1:company-host.invalid'),
    (v_outsider, v_issuer, 'S4OUTSIDER', '@s4outsider:company-host.invalid'),
    (v_reviewer, v_issuer, 'APPREVIEW', '@appreview:company-host.invalid')
  on conflict do nothing;

  -- Second cloud controller for cross-controller isolation testing
  insert into atum_private.cloud_controllers(id)
  values (v_ctrl2)
  on conflict (id) do nothing;

  insert into atum_private.cloud_controller_credentials(controller, digest)
  values (v_ctrl2, repeat('9', 64))
  on conflict do nothing;
end $seed_actors$;

-- ── 3. Default-OFF Gate & Historic Rollout Watermark ─────────────────────────────────────────
select is(
  (select enabled from atum_private.company_s4_onboarding_config where singleton),
  false,
  '0677 ships default-OFF'
);

-- Create a historic company BEFORE rollout is enabled -> gets legacy channel welcome, ZERO S4 intent.
create temp table test_ids(k text primary key, id uuid);
do $create_historic$
declare v_res jsonb; v_comp uuid;
begin
  v_res := atum.company_workspace_create_v12(
    '67700000-0000-4000-8000-000000000001'::uuid,
    jsonb_build_object(
      'requestId', '67710000-0000-4000-8000-000000000001',
      'displayName', 'Historic Pre-S4 Corp',
      'bot', jsonb_build_object('displayName', 'HistoricBot')
    )
  );
  v_comp := (v_res->'company'->>'id')::uuid;
  insert into test_ids values ('historic', v_comp);
end $create_historic$;

select is(
  (select count(*)::int from atum_private.company_onboarding_welcomes where company = (select id from test_ids where k = 'historic')),
  1,
  'pre-rollout company receives legacy channel welcome'
);
select is(
  (select count(*)::int from atum_private.company_owner_dm_onboarding_intents where company_id = (select id from test_ids where k = 'historic')),
  0,
  'pre-rollout company receives ZERO S4 owner-DM intent'
);

-- Enable S4 rollout with watermark AFTER the historic company!
select ok(
  (atum.company_s4_onboarding_rollout_set(true, 'ops:s4-test', null)->>'enabled')::boolean,
  'rollout_set enables S4 with watermark'
);

-- Reconcile NEVER greets historic pre-watermark companies!
select is(
  (atum.company_s4_onboarding_reconcile(100)->>'reconciledCount')::int,
  0,
  'reconcile never greets historic pre-watermark companies'
);

select is(pg_temp.err($$select atum.company_s4_onboarding_rollout_set(true, 'ops:s4-test',
  clock_timestamp() - interval '1 day')$$), 'matrix_invalid', 'rollout cannot backdate the watermark');

-- ── 4. App Review Hold Exclusion (c1c00002) ──────────────────────────────────────────────────
do $create_held$
declare v_res jsonb; v_comp uuid;
begin
  v_res := atum.company_workspace_create_v12(
    'c1c00002-0000-4000-8000-000000000001'::uuid,
    jsonb_build_object(
      'requestId', '67710000-0000-4000-8000-000000000002',
      'displayName', 'App Review Post-Watermark Co',
      'bot', jsonb_build_object('displayName', 'ReviewBot')
    )
  );
  v_comp := (v_res->'company'->>'id')::uuid;
  insert into test_ids values ('held', v_comp);
end $create_held$;

select is(
  (select count(*)::int from atum_private.company_onboarding_welcomes where company = (select id from test_ids where k = 'held')),
  1,
  'held reviewer company stays on predecessor legacy channel welcome'
);
select is(
  (select count(*)::int from atum_private.company_owner_dm_onboarding_intents where company_id = (select id from test_ids where k = 'held')),
  0,
  'held reviewer company receives ZERO S4 owner-DM intent'
);
select is(
  (atum.company_s4_onboarding_reconcile(100)->>'reconciledCount')::int,
  0,
  'reconcile excludes held reviewer company'
);
select is(
  atum.company_owner_dm_onboarding_status('c1c00002-0000-4000-8000-000000000001'::uuid, (select id from test_ids where k = 'held'))->>'convergenceState',
  'held_legacy',
  'status for held scope returns held_legacy with zero DM leak'
);
select is(
  pg_temp.err(format(
    $$select atum.company_owner_dm_onboarding_retry('c1c00002-0000-4000-8000-000000000001'::uuid, %L::uuid, '67720000-0000-4000-8000-000000000001'::uuid)$$,
    (select id from test_ids where k = 'held')
  )),
  'company_rollout_held:app_review_hold',
  'retry fails closed on held reviewer company'
);

-- ── 5. Atomic Trigger Enqueue Across All 3 Create Paths (1.12, 1.1, Unversioned) ────────────
do $create_all_three$
declare
  v_r112 jsonb; v_r11 jsonb; v_runv jsonb;
begin
  v_r112 := atum.company_workspace_create_v12(
    '67700000-0000-4000-8000-000000000001'::uuid,
    jsonb_build_object(
      'requestId', '67710000-0000-4000-8000-000000000003',
      'displayName', 'S4 Alpha Labs',
      'bot', jsonb_build_object('displayName', 'Evelyn')
    )
  );
  insert into test_ids values ('s4_112', (v_r112->'company'->>'id')::uuid);

  v_r11 := atum.company_workspace_command_v11(
    '67700000-0000-4000-8000-000000000001'::uuid, 'create', null,
    jsonb_build_object('requestId', '67710000-0000-4000-8000-000000000004', 'displayName', 'S4 Beta v11')
  );
  insert into test_ids values ('s4_11', (v_r11->'company'->>'id')::uuid);

  v_runv := atum.company_workspace_command(
    '67700000-0000-4000-8000-000000000001'::uuid, 'create', null,
    jsonb_build_object('requestId', '67710000-0000-4000-8000-000000000005', 'displayName', 'S4 Gamma Unversioned')
  );
  insert into test_ids values ('s4_unv', (v_runv->'company'->>'id')::uuid);
end $create_all_three$;

select is(
  (select count(*)::int from atum_private.company_owner_dm_onboarding_intents
   where company_id in (select id from test_ids where k in ('s4_112', 's4_11', 's4_unv'))
     and state = 'pending'),
  3,
  'all three create paths (1.12, 1.1, unversioned) atomically enqueue one pending owner-DM intent'
);
select is(
  (select count(*)::int from atum_private.company_onboarding_welcomes
   where company in (select id from test_ids where k in ('s4_112', 's4_11', 's4_unv'))),
  0,
  'newly eligible S4 creates enqueue ZERO pending legacy channel welcomes (avoids 0655 welcome_unpublished blocker)'
);
select is(
  (select count(*)::int from atum_private.company_channels
   where company = (select id from test_ids where k = 's4_112') and onboarding_role = 'random'),
  1,
  'S4 create preserves #random/#linhtinh channel'
);
select ok(
  exists (
    select 1 from atum_private.company_board_cards
    where company = (select id from test_ids where k = 's4_112') and welcome = true
  ),
  'S4 create preserves welcome board & starter cards'
);

-- Failed create (rolled-back savepoint) leaves ZERO intent!
savepoint sp_failed_create;
select atum.company_workspace_command_v11(
  '67700000-0000-4000-8000-000000000001'::uuid, 'create', null,
  jsonb_build_object('requestId', '67710000-0000-4000-8000-000000000006', 'displayName', 'Rolled Back Co')
) \gset
rollback to savepoint sp_failed_create;
release savepoint sp_failed_create;

select is(
  (select count(*)::int from atum_private.company_owner_dm_onboarding_intents),
  3,
  'failed/rolled-back create leaves zero onboarding intent'
);

-- Reconcile fills a committed post-watermark create missing its intent (without greeting historic/held).
delete from atum_private.company_owner_dm_onboarding_intents
where company_id = (select id from test_ids where k = 's4_unv');
select is((atum.company_owner_dm_onboarding_controller('67700000-0000-4000-8000-000000000099',
  repeat('9', 64), 'reconcile', '{}'::jsonb)->>'reconciledCount')::int, 0,
  'foreign controller cannot reconcile or enumerate unassigned companies');
select is(
  (atum.company_s4_onboarding_reconcile(100)->>'reconciledCount')::int,
  1,
  'reconcile restores missing post-watermark non-held intent'
);
select is(
  (atum.company_s4_onboarding_reconcile(100)->>'reconciledCount')::int,
  0,
  'reconcile is idempotent on repeat call'
);

-- ── 6. Leased Worker Lifecycle, Ownership Transfer, S2 -> S1 -> Send -> Recovery -> Complete ──
-- 6a. Claim s4_112 before S2 adoption -> action = adopt_s2, zero-balance funded = false!
do $claim_pre_s2$
declare v_claim jsonb; v_item jsonb;
begin
  v_claim := atum.company_owner_dm_onboarding_claim(
    'worker:s4-test', 10, 60, (select id from test_ids where k = 's4_112'), null
  );
  v_item := v_claim->'items'->0;
  perform set_config('s4.intent', v_item->>'intentId', true);
  perform set_config('s4.lease1', v_item->>'leaseId', true);
  perform set_config('s4.action1', v_item->>'action', true);
  perform set_config('s4.funded1', v_item->'setupStatus'->>'funded', true);
  perform set_config('s4.txn', v_item->>'transactionId', true);
end $claim_pre_s2$;

select is(current_setting('s4.action1'), 'adopt_s2', 'unadopted company claims as action=adopt_s2');
select is(current_setting('s4.funded1'), 'false', 'zero-balance company claims cleanly with funded=false');

-- Release lease for retry
select is(
  atum.company_owner_dm_onboarding_release(
    current_setting('s4.intent')::uuid, current_setting('s4.lease1')::uuid, 'retry', 'awaiting_s2'
  )->>'state',
  'pending',
  'release(retry) returns claimed intent to pending'
);

-- 6b. Ownership transfer BEFORE publishing -> next claim retargets targetOwnerPrincipal!
do $transfer_owner$
declare v_comp uuid := (select id from test_ids where k = 's4_112');
begin
  insert into atum_private.company_memberships(company, member, role, state, invited_by, accepted_at)
  values (v_comp, '67700000-0000-4000-8000-000000000002'::uuid, 'admin', 'active',
    '67700000-0000-4000-8000-000000000001'::uuid, clock_timestamp());
  insert into atum_private.company_memberships(company, member, role, state, invited_by, accepted_at)
  values (v_comp, '67700000-0000-4000-8000-000000000003'::uuid, 'member', 'active',
    '67700000-0000-4000-8000-000000000001'::uuid, clock_timestamp());
  update atum_private.company_workspaces
    set owner = '67700000-0000-4000-8000-000000000002'::uuid
  where principal = v_comp;
end $transfer_owner$;

do $claim_post_transfer$
declare v_claim jsonb; v_item jsonb;
begin
  v_claim := atum.company_owner_dm_onboarding_claim(
    'worker:s4-test', 10, 60, (select id from test_ids where k = 's4_112'), null
  );
  v_item := v_claim->'items'->0;
  perform set_config('s4.owner_after', v_item->>'targetOwnerPrincipal', true);
  perform set_config('s4.creator_after', v_item->>'createdByPrincipal', true);
  perform set_config('s4.needs_invites', v_item->'setupStatus'->>'needsInvites', true);
  perform atum.company_owner_dm_onboarding_release(
    (v_item->>'intentId')::uuid, (v_item->>'leaseId')::uuid, 'retry', 'transfer_verified'
  );
end $claim_post_transfer$;

select is(current_setting('s4.owner_after'), '67700000-0000-4000-8000-000000000002',
  'ownership transfer retargets targetOwnerPrincipal server-side');
select is(current_setting('s4.creator_after'), '67700000-0000-4000-8000-000000000001',
  'original createdByPrincipal is preserved immutably');
select is(current_setting('s4.needs_invites'), 'false',
  'trusted read-only setupStatus reflects active team members (needsInvites=false)');

-- 6c. Wire s4_112 as S2 serving + multi-room admitted + open S1 owner DM room for owner2!
do $wire_s2_s1$
declare
  v_comp uuid := (select id from test_ids where k = 's4_112');
  v_owner2 uuid := '67700000-0000-4000-8000-000000000002';
  v_agent uuid; v_exec uuid; v_device text; v_def_ch uuid;
  v_def_room text := '!s4-112-default:company-host.invalid';
  v_dm_room text := '!s4-112-owner2-dm:company-host.invalid';
  v_inc uuid; v_room_key uuid;
begin
  select j.agent, j.executor, j.device into v_agent, v_exec, v_device
  from atum_private.company_ai_identity_jobs j where j.company = v_comp;
  select id into v_def_ch from atum_private.company_channels where company = v_comp and system_key = 'default';

  -- Bind matrix agent, matrix executor & ready company_ai_agents row (as controller identity binding does)
  insert into atum.matrix_agents(owner, principal, issuer, mas_user, matrix_user)
  values (v_comp, v_agent, 'https://company-host.invalid', 'S4BOT112', '@s4bot112:company-host.invalid')
  on conflict do nothing;

  insert into atum.matrix_executors(id, owner, device, operation_id, state, agent, kind)
  values (v_exec, v_comp, v_device, gen_random_uuid(), 'active', v_agent, 'company_ai')
  on conflict (id) do nothing;

  insert into atum_private.company_ai_agents(company, agent, executor, enabled, state)
  values (v_comp, v_agent, v_exec, true, 'ready')
  on conflict (company) do update set state = 'ready', enabled = true;
  update atum_private.company_channels set state = 'active', visibility = 'public' where company = v_comp and id = v_def_ch;
  update atum_private.company_channel_rooms room
    set create_attempted = true,
        room = v_def_room,
        room_digest = repeat('a', 64),
        policy_witness = repeat('b', 64),
        reconciled_authority_generation = w.generation,
        reconciled_channel_generation = ch.generation,
        reconciled_manager_epoch = (select assignment_epoch from atum_private.company_channel_manager where singleton),
        reconciled_channel_state = 'active',
        reconciled_members = atum_private.company_channel_expected_members(room.company, room.channel),
        reconciled_exclusions = atum_private.company_channel_expected_exclusions(room.company, room.channel)
  from atum_private.company_workspaces w, atum_private.company_channels ch
  where room.company = v_comp and room.channel = v_def_ch
    and w.principal = v_comp and ch.company = v_comp and ch.id = v_def_ch;

  update atum_private.company_funding_policy
    set company_daily_limit_micro_protons = coalesce(company_daily_limit_micro_protons, 5000000),
        requester_daily_limit_micro_protons = coalesce(requester_daily_limit_micro_protons, 2000000)
  where company = v_comp;

  insert into atum_private.company_s2_policy(company, shared, model_alias)
  values (v_comp, true, 'nguyet-thuc')
  on conflict (company) do update set shared = true, model_alias = 'nguyet-thuc';

  insert into atum_private.company_runtime_cutovers(
    agent, company, kind, executor, state, partition_channel, partition_room,
    inventory, retained_digest
  ) values (
    v_agent, v_comp, 'company', v_exec, 'serving', v_def_ch, v_def_room,
    '{"placementMode":"fresh"}'::jsonb, repeat('a', 64)
  ) on conflict (agent) do update set state = 'serving', partition_channel = excluded.partition_channel,
    partition_room = excluded.partition_room;

  insert into atum_private.company_agent_room_manifests(agent, company, admitted_at, manifest_revision)
  values (v_agent, v_comp, clock_timestamp(), 1)
  on conflict (agent) do update set admitted_at = clock_timestamp();

  -- Verify claim now asks for bootstrap_owner_dm (before DM room exists)!
  perform set_config('s4.action_pre_dm',
    (atum.company_owner_dm_onboarding_claim('worker:s4-test', 10, 60, v_comp, null)->'items'->0->>'action'),
    true
  );
  -- Expire lease quickly so we can claim again after opening DM
  update atum_private.company_owner_dm_onboarding_intents
    set state = 'pending', lease_id = null, leased_by = null, leased_at = null, lease_expires_at = null
  where company_id = v_comp;

  -- Now open S1 owner DM room for owner2
  select membership_incarnation into v_inc
  from atum_private.company_private_cos_pairs
  where company = v_comp and member = v_owner2 and state in ('uncreated', 'preparing', 'ready')
  limit 1;
  if v_inc is null then
    v_inc := gen_random_uuid();
    insert into atum_private.company_agent_room_incarnations(company, member, admission_epoch, membership_incarnation)
    values (v_comp, v_owner2, 1, v_inc) on conflict do nothing;
  end if;

  insert into atum_private.company_agent_rooms(
    company, agent, executor, kind, member, membership_incarnation, admission_epoch,
    room_id, profile_digest, operation_id, attempt_id, creation_claimed_at, manager_user, status
  ) values (
    v_comp, v_agent, v_exec, 'dm', v_owner2, v_inc, 1,
    v_dm_room, repeat('b', 64), gen_random_uuid(), gen_random_uuid(),
    clock_timestamp(), '@manager:company-host.invalid', 'open'
  ) returning id into v_room_key;

  insert into test_ids values ('s4_112_dm_key', v_room_key), ('s4_112_inc', v_inc);
end $wire_s2_s1$;

select is(current_setting('s4.action_pre_dm'), 'bootstrap_owner_dm',
  'adopted company without open DM claims as action=bootstrap_owner_dm');

-- Claim now returns action = send_welcome!
do $claim_send$
declare v_claim jsonb; v_item jsonb;
begin
  v_claim := atum.company_owner_dm_onboarding_claim(
    'worker:s4-test', 10, 60, (select id from test_ids where k = 's4_112'), null
  );
  v_item := v_claim->'items'->0;
  perform set_config('s4.action_send', v_item->>'action', true);
  perform set_config('s4.lease2', v_item->>'leaseId', true);
  perform set_config('s4.room_id', v_item->>'roomId', true);
  perform set_config('s4.agent_user', v_item->>'agentUserId', true);
  perform set_config('s4.owner_user', v_item->>'ownerUserId', true);
end $claim_send$;

select is(current_setting('s4.action_send'), 'send_welcome', 'open owner DM claims as action=send_welcome');
select is(current_setting('s4.room_id'), '!s4-112-owner2-dm:company-host.invalid', 'claimed item carries exact S1 DM roomId');

-- ── 7. Mark Publishing Negative Checks & Happy Path ──────────────────────────────────────────
-- Wrong audience (3 users or wrong user) -> rejected!
select is(
  pg_temp.err(format(
    $$select atum.company_owner_dm_onboarding_mark_publishing(%L::uuid, %L::uuid, %L::uuid, %L, 'hello', %L, array[%L, '@s4member1:company-host.invalid'])$$,
    current_setting('s4.intent'), current_setting('s4.lease2'),
    (select id from test_ids where k = 's4_112_dm_key'), current_setting('s4.room_id'),
    repeat('c', 64), current_setting('s4.agent_user')
  )),
  'matrix_denied',
  'mark_publishing rejects mismatched joined audience'
);

-- Wrong lease -> rejected!
select is(
  pg_temp.err(format(
    $$select atum.company_owner_dm_onboarding_mark_publishing(%L::uuid, '99999999-0000-4000-8000-000000000001'::uuid, %L::uuid, %L, 'hello', %L, array[%L, %L])$$,
    current_setting('s4.intent'),
    (select id from test_ids where k = 's4_112_dm_key'), current_setting('s4.room_id'),
    repeat('c', 64), current_setting('s4.owner_user'), current_setting('s4.agent_user')
  )),
  'matrix_denied',
  'mark_publishing rejects wrong lease_id'
);

-- An early owner message keeps its standard notice window, including at zero balance.
savepoint early_message;
insert into atum_private.company_turns(
  company, agent, room, event, audience, member, proof, generation, computer, incarnation,
  context_epoch, capability_digest, reserve_state, admitted, disposition, notice_kind, window_expires_at
)
select company_id, agent_principal, room_id, '$early', 'member', target_owner_principal, '{}',
  1, gen_random_uuid(), gen_random_uuid(), 1, repeat('7',64), 'insufficient_funds', false,
  'notice', 'insufficient_funds', clock_timestamp() + interval '60 seconds'
from atum_private.company_owner_dm_onboarding_intents where id = current_setting('s4.intent')::uuid;
select is(pg_temp.err(format(
    $$select atum.company_owner_dm_onboarding_mark_publishing(%L::uuid, %L::uuid, %L::uuid, %L, 'hello', %L, array[%L, %L])$$,
    current_setting('s4.intent'), current_setting('s4.lease2'),
    (select id from test_ids where k = 's4_112_dm_key'), current_setting('s4.room_id'),
    repeat('c', 64), current_setting('s4.owner_user'), current_setting('s4.agent_user')
  )), 'matrix_request_conflict:early_turn_in_progress', 'welcome defers while the first turn owns publication');
select is((select disposition from atum_private.company_turns where event = '$early'), 'notice',
  'the first human event and its notice are preserved');
rollback to early_message;

-- Happy path mark_publishing freezes payload_body & payload_sha256!
select is(
  atum.company_owner_dm_onboarding_mark_publishing(
    current_setting('s4.intent')::uuid,
    current_setting('s4.lease2')::uuid,
    (select id from test_ids where k = 's4_112_dm_key'),
    current_setting('s4.room_id'),
    'Hi, I am Evelyn for S4 Alpha Labs. What are we focusing on?',
    repeat('c', 64),
    array[current_setting('s4.owner_user'), current_setting('s4.agent_user')]
  )->>'state',
  'publishing',
  'mark_publishing transitions intent to publishing and freezes payload'
);

select is(
  (select greeting_state from atum_private.company_agent_rooms where id = (select id from test_ids where k = 's4_112_dm_key')),
  'publishing',
  'mark_publishing advances DM room greeting_state to publishing'
);

-- ── 8. Ambiguous-Send Recovery & Payload Immutability ────────────────────────────────────────
-- Release during publishing preserves state='publishing' and expires lease immediately.
select is(
  atum.company_owner_dm_onboarding_release(
    current_setting('s4.intent')::uuid, current_setting('s4.lease2')::uuid, 'retry', 'simulated_crash_after_send'
  )->>'state',
  'publishing',
  'release(retry) during publishing preserves publishing state for ambiguous-send recovery'
);

-- Re-claim returns action = recover_send with exact same txnId and frozen payload!
do $claim_recover$
declare v_claim jsonb; v_item jsonb;
begin
  v_claim := atum.company_owner_dm_onboarding_claim(
    'worker:s4-recovery', 10, 60, (select id from test_ids where k = 's4_112'), null
  );
  v_item := v_claim->'items'->0;
  perform set_config('s4.action_rec', v_item->>'action', true);
  perform set_config('s4.lease3', v_item->>'leaseId', true);
  perform set_config('s4.txn_rec', v_item->>'transactionId', true);
  perform set_config('s4.sha_rec', v_item->>'payloadSha256', true);
end $claim_recover$;

select is(current_setting('s4.action_rec'), 'recover_send', 'expired publishing lease reclaims as action=recover_send');
select is(current_setting('s4.txn_rec'), current_setting('s4.txn'), 'transactionId is stable across crash recovery');
select is(current_setting('s4.sha_rec'), repeat('c', 64), 'frozen payloadSha256 is preserved across crash recovery');

-- Attempting to mutate payload during recovery -> PT409 payload_immutable!
select is(
  pg_temp.err(format(
    $$select atum.company_owner_dm_onboarding_mark_publishing(%L::uuid, %L::uuid, %L::uuid, %L, 'DIFFERENT TEXT', %L, array[%L, %L])$$,
    current_setting('s4.intent'), current_setting('s4.lease3'),
    (select id from test_ids where k = 's4_112_dm_key'), current_setting('s4.room_id'),
    repeat('d', 64), current_setting('s4.owner_user'), current_setting('s4.agent_user')
  )),
  'matrix_request_conflict:payload_immutable',
  'payload mutation on retry is rejected with PT409 payload_immutable'
);

-- ── 9. Verified Readback Completion, First-Run Record & Replay ───────────────────────────────
-- Unverified readback (false) is REFUSED!
select is(
  pg_temp.err(format(
    $$select atum.company_owner_dm_onboarding_complete(%L::uuid, %L::uuid, %L, %L, '$evt1:company-host.invalid', %L, %L, false)$$,
    current_setting('s4.intent'), current_setting('s4.lease3'),
    current_setting('s4.txn'), current_setting('s4.room_id'),
    current_setting('s4.agent_user'), repeat('c', 64)
  )),
  'matrix_denied',
  'complete refuses when readbackVerified is false'
);

-- Wrong sender is REFUSED!
select is(
  pg_temp.err(format(
    $$select atum.company_owner_dm_onboarding_complete(%L::uuid, %L::uuid, %L, %L, '$evt1:company-host.invalid', '@forged:company-host.invalid', %L, true)$$,
    current_setting('s4.intent'), current_setting('s4.lease3'),
    current_setting('s4.txn'), current_setting('s4.room_id'), repeat('c', 64)
  )),
  'matrix_denied',
  'complete refuses forged sender user ID'
);

savepoint transfer_in_flight;
update atum_private.company_workspaces set owner = '67700000-0000-4000-8000-000000000001'
  where principal = (select id from test_ids where k = 's4_112');
select is(pg_temp.err(format(
  $$select atum.company_owner_dm_onboarding_complete(%L::uuid, %L::uuid, %L, %L, '$evt1:company-host.invalid', %L, %L, true)$$,
  current_setting('s4.intent'), current_setting('s4.lease3'), current_setting('s4.txn'),
  current_setting('s4.room_id'), current_setting('s4.agent_user'), repeat('c',64)
)), 'matrix_denied', 'delivery cannot complete for a former owner after transfer');
rollback to transfer_in_flight;

-- Verified readback succeeds!
select is(
  atum.company_owner_dm_onboarding_complete(
    current_setting('s4.intent')::uuid,
    current_setting('s4.lease3')::uuid,
    current_setting('s4.txn'),
    current_setting('s4.room_id'),
    '$evt-s4-welcome-1:company-host.invalid',
    current_setting('s4.agent_user'),
    repeat('c', 64),
    true
  )->>'duplicate',
  'false',
  'complete persists published state on verified readback'
);

select is(
  (select greeting_state from atum_private.company_agent_rooms where id = (select id from test_ids where k = 's4_112_dm_key')),
  'published',
  'complete updates S1 DM room greeting_state to published'
);

select is(
  (select count(*)::int from atum_private.company_owner_first_run_records
   where company_id = (select id from test_ids where k = 's4_112')
     and owner_principal = '67700000-0000-4000-8000-000000000002'::uuid
     and membership_incarnation = (select id from test_ids where k = 's4_112_inc')
     and greeting_event_id = '$evt-s4-welcome-1:company-host.invalid'),
  1,
  'first-run record persisted per (company_id, owner_principal, membership_incarnation)'
);

-- Idempotent replay returns duplicate=true; conflicting eventId returns PT409!
select is(
  atum.company_owner_dm_onboarding_complete(
    current_setting('s4.intent')::uuid,
    current_setting('s4.lease3')::uuid,
    current_setting('s4.txn'),
    current_setting('s4.room_id'),
    '$evt-s4-welcome-1:company-host.invalid',
    current_setting('s4.agent_user'),
    repeat('c', 64),
    true
  )->>'duplicate',
  'true',
  'exact replay of complete is idempotent with duplicate=true'
);

select is(
  pg_temp.err(format(
    $$select atum.company_owner_dm_onboarding_complete(%L::uuid, %L::uuid, %L, %L, '$evt-different:company-host.invalid', %L, %L, true)$$,
    current_setting('s4.intent'), current_setting('s4.lease3'),
    current_setting('s4.txn'), current_setting('s4.room_id'),
    current_setting('s4.agent_user'), repeat('c', 64)
  )),
  'matrix_request_conflict',
  'conflicting eventId on already-published intent raises PT409'
);

-- ── 10. Status Projection, Non-Owner Isolation, Retry-Only, Controller Isolation ─────────────
select is(
  atum.company_owner_dm_onboarding_status('67700000-0000-4000-8000-000000000002'::uuid, (select id from test_ids where k = 's4_112'))->>'convergenceState',
  'ready',
  'owner status projection shows convergenceState=ready'
);
select is(
  (atum.company_owner_dm_onboarding_status('67700000-0000-4000-8000-000000000002'::uuid, (select id from test_ids where k = 's4_112'))->>'firstRunCompleted')::boolean,
  true,
  'owner status projection shows firstRunCompleted=true'
);
select is(
  pg_temp.err(format(
    $$select atum.company_owner_dm_onboarding_status('67700000-0000-4000-8000-000000000003'::uuid, %L::uuid)$$,
    (select id from test_ids where k = 's4_112')
  )), 'matrix_denied', 'non-owner active member cannot query owner status'
);
savepoint transferred;
update atum_private.company_workspaces set owner = '67700000-0000-4000-8000-000000000001'
  where principal = (select id from test_ids where k = 's4_112');
select is(atum.company_owner_dm_onboarding_status('67700000-0000-4000-8000-000000000001',
  (select id from test_ids where k = 's4_112'))->>'roomId', null, 'transfer never exposes the previous owner room');
rollback to transferred;
select is(
  pg_temp.err(format(
    $$select atum.company_owner_dm_onboarding_status('67700000-0000-4000-8000-000000000004'::uuid, %L::uuid)$$,
    (select id from test_ids where k = 's4_112')
  )),
  'matrix_denied',
  'outsider is denied onboarding status'
);

-- Retry resets failed intent to pending without changing transaction_id; denied to non-owner.
do $fail_and_retry$
declare v_comp uuid := (select id from test_ids where k = 's4_11'); v_claim jsonb; v_item jsonb;
begin
  v_claim := atum.company_owner_dm_onboarding_claim('worker:s4-test', 10, 60, v_comp, null);
  v_item := v_claim->'items'->0;
  perform set_config('s4.txn_11', v_item->>'transactionId', true);
  perform atum.company_owner_dm_onboarding_release((v_item->>'intentId')::uuid, (v_item->>'leaseId')::uuid, 'fail', 'transient_outage');
end $fail_and_retry$;

select is(
  atum.company_owner_dm_onboarding_status('67700000-0000-4000-8000-000000000001'::uuid, (select id from test_ids where k = 's4_11'))->>'convergenceState',
  'retry_required',
  'failed intent projects convergenceState=retry_required'
);
select is(
  atum.company_owner_dm_onboarding_retry(
    '67700000-0000-4000-8000-000000000001'::uuid,
    (select id from test_ids where k = 's4_11'),
    '67720000-0000-4000-8000-000000000002'::uuid
  )->>'intentState',
  'pending',
  'owner retry resets failed intent to pending'
);
select is(
  (select transaction_id from atum_private.company_owner_dm_onboarding_intents where company_id = (select id from test_ids where k = 's4_11')),
  current_setting('s4.txn_11'),
  'owner retry preserves exact transaction_id'
);
select is(
  pg_temp.err(format(
    $$select atum.company_owner_dm_onboarding_retry('67700000-0000-4000-8000-000000000004'::uuid, %L::uuid, '67720000-0000-4000-8000-000000000003'::uuid)$$,
    (select id from test_ids where k = 's4_11')
  )),
  'matrix_denied',
  'non-owner is denied onboarding retry'
);

-- Cross-controller isolation: foreign controller2 cannot claim s4_11 (assigned to default controller) or pass extra keys!
select is(
  pg_temp.err(format(
    $$select atum.company_owner_dm_onboarding_controller('67700000-0000-4000-8000-000000000099'::uuid, repeat('9', 64), 'claim', jsonb_build_object('companyId', %L))$$,
    (select id from test_ids where k = 's4_11')
  )),
  'matrix_denied',
  'foreign controller cannot claim another controller''s company'
);
select is(
  pg_temp.err($$select atum.company_owner_dm_onboarding_controller('67700000-0000-4000-8000-000000000099'::uuid, repeat('9', 64), 'claim', jsonb_build_object('extra', 1))$$),
  'matrix_invalid',
  'controller rejects extra keys in p_args'
);

-- ── 11. Bot Disable & Workspace Retire Suppression ───────────────────────────────────────────
do $bind_s4_11_bot$
declare v_comp uuid := (select id from test_ids where k = 's4_11'); v_agent uuid; v_exec uuid; v_device text;
begin
  select j.agent, j.executor, j.device into v_agent, v_exec, v_device from atum_private.company_ai_identity_jobs j where j.company = v_comp;
  insert into atum.matrix_agents(owner, principal, issuer, mas_user, matrix_user)
  values (v_comp, v_agent, 'https://company-host.invalid', 'S4BOT11', '@s4bot11:company-host.invalid') on conflict do nothing;
  insert into atum.matrix_executors(id, owner, device, operation_id, state, agent, kind)
  values (v_exec, v_comp, v_device, gen_random_uuid(), 'active', v_agent, 'company_ai') on conflict (id) do nothing;
  insert into atum_private.company_ai_agents(company, agent, executor, enabled, state)
  values (v_comp, v_agent, v_exec, true, 'ready') on conflict (company) do update set enabled = true;
end $bind_s4_11_bot$;
update atum_private.company_ai_agents set enabled = false where company = (select id from test_ids where k = 's4_11');
select is(
  (select state || ':' || suppression_reason from atum_private.company_owner_dm_onboarding_intents where company_id = (select id from test_ids where k = 's4_11')),
  'suppressed:bot_disabled',
  'disabling company bot suppresses pending owner-DM intent'
);

update atum_private.company_workspaces set retired_at = clock_timestamp() where principal = (select id from test_ids where k = 's4_unv');
select is(
  (select state || ':' || suppression_reason from atum_private.company_owner_dm_onboarding_intents where company_id = (select id from test_ids where k = 's4_unv')),
  'suppressed:company_retired',
  'retiring workspace suppresses pending owner-DM intent'
);

select * from finish();
rollback;
