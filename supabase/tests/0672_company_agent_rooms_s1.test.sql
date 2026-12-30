-- REQ-TEAMSPACE-SIMPLE-BASE-01 · S1-A · pgTAP Suite for Migration 0672
-- Covers:
--   1. Standing Rule 1 (RLS, revocations, SECURITY DEFINER, search_path, _pre_0672 owner-only, 0655 ledger intact)
--   2. App Review Hold Isolation (pinned c1c00001, pinned c1c00002, new company by c1c00002 + ownership transfer,
--      c1c00002 joining an already-adopted company stays on predecessor while non-held members use S1 multi-room)
--   3. Multi-Room Authority table CHECKs, uniqueness, default channel seed, monotonic manifest revision
--   4. Private CoS Wire Adapter (read-only GET uncreated/preparing/ready, POST 1.1 preparing receipt, dedupe/conflict,
--      claim/bind/recover/quarantine/complete_open, delayed completion cannot revive departure)
--   5. Simultaneous Multi-Room Open Turns (channel + DM A + DM B without false busy; same-room serialization;
--      company_turn_readers v1/v2; board tasks restricted to channel proofs; health v1/v2 + >256 overflow rejection)
--   6. GBrain (0659) Isolation Guard (withholds owner-inherited grant from DMs and unproved channel readers)
--   7. Member Departure, Rejoin (fresh room/storage/epoch), Shared Bot Survival, and MAS-Confirmed Deletion Schedule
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
    raise exception using errcode = 'S1672', message = coalesce(v, '<null>');
  exception when sqlstate 'S1672' then
    return sqlerrm;
  end;
end $$;

create function pg_temp.g(p_name text) returns uuid language sql as $$ select current_setting(p_name)::uuid $$;
create function pg_temp.dig(p_text text) returns text language sql as $$
  select encode(sha256(convert_to(p_text, 'UTF8')), 'hex') $$;
create function pg_temp.now_ms(p_age_seconds numeric default 0) returns bigint language sql as $$
  select ((extract(epoch from clock_timestamp()) - p_age_seconds) * 1000)::bigint $$;
create function pg_temp.def_room() returns text language sql as $$
  select room from atum_private.company_channel_rooms where channel = pg_temp.g('d0.channel') $$;

-- ── 1. Standing Rule 1 & Predecessor Integrity ───────────────────────────────────────────────
select is((select count(*)::int from pg_class c join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'atum_private' and c.relkind = 'r'
    and c.relname in (
      'company_agent_rooms_predecessors', 'company_rollout_holds', 'company_agent_rooms',
      'company_agent_room_manifests', 'company_agent_room_ensure_requests', 'company_agent_room_erasures',
      'company_agent_room_brain_ctx'
    )
    and c.relrowsecurity), 7, 'all seven new 0672 tables live in atum_private with RLS enabled');

select is((select count(*)::int from pg_class c join pg_namespace n on n.oid = c.relnamespace
  cross join unnest(array['anon', 'authenticated', 'service_role', 'ledger_service']) r(role)
  cross join unnest(array['select', 'insert', 'update', 'delete', 'truncate', 'references', 'trigger']) p(priv)
  where n.nspname = 'atum_private' and c.relkind = 'r'
    and c.relname in (
      'company_agent_rooms_predecessors', 'company_rollout_holds', 'company_agent_rooms',
      'company_agent_room_manifests', 'company_agent_room_ensure_requests', 'company_agent_room_erasures',
      'company_agent_room_brain_ctx'
    )
    and has_table_privilege(r.role, c.oid, p.priv)), 0,
  'no client or service role holds any direct table privilege on new 0672 tables');

select is((select count(*)::int from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  cross join unnest(array['public', 'anon', 'authenticated']) r(role)
  where n.nspname in ('atum', 'atum_private')
    and (
      p.proname like 'company\_rollout\_%'
      or p.proname like 'company\_agent\_room%'
      or p.proname like 'company\_multi\_room\_%'
      or p.proname in ('company_s2_policy_rollout_hold_guard', 'company_turns_close_room',
        'company_s2_allowed_rooms', 'company_s2_health_rooms_valid', 'host_company_room_manifest',
        'company_brain_multi_room_guard', 'host_company_brain_turn_retrieval',
        'account_deletion_agent_room_scheduled_request')
      or p.proname like '%\_pre\_0672'
      or p.oid in (select signature::regprocedure from atum_private.company_agent_rooms_predecessors)
    )
    and has_function_privilege(r.role, p.oid, 'execute')), 0,
  'no 0672 function or _pre_0672 copy is executable by public, anon, or authenticated');

select is((select count(*)::int from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) acl
  where n.nspname in ('atum', 'atum_private') and p.proname like '%\_pre\_0672' and acl.grantee <> p.proowner), 0,
  'every _pre_0672 predecessor copy is strictly owner-only');

select is((select count(*)::int from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'atum'
    and (p.proname like 'company\_agent\_room%' or p.proname in ('host_company_room_manifest', 'host_company_brain_turn_retrieval'))
    and (not p.prosecdef or not coalesce(p.proconfig @> array['search_path=pg_catalog, pg_temp'], false)
      or has_function_privilege('service_role', p.oid, 'execute') <> (p.proname like 'company\_agent\_room%'))), 0,
  'all new atum RPCs are SECURITY DEFINER, pinned search_path, and host-only RPCs exclude service_role');

select is((select count(*)::int from atum_private.company_agent_rooms_predecessors), 14,
  'fourteen 0672 predecessors recorded');
select is((select count(*)::int from atum_private.company_agent_rooms_predecessors p
  where p.mode = 'wrap' and md5((select prosrc from pg_proc where oid = p.copy_signature::regprocedure)) = p.body_md5), 2,
  'both wrapped predecessors have byte-identical _pre_0672 copies');
select is((select count(*)::int from atum_private.company_agent_rooms_predecessors p
  where md5((select prosrc from pg_proc where oid = p.signature::regprocedure)) = p.installed_md5), 14,
  'all fourteen 0672 installed bodies match the rollback MD5 ledger');
select is((select count(*)::int from atum_private.company_s2_predecessors p
  where md5((select prosrc from pg_proc where oid = p.signature::regprocedure)) = p.installed_md5), 14,
  'all fourteen 0655 predecessor installed_md5 hashes remain 100% untouched');

-- ── 2. App Review Hold Isolation (c1c00001 & c1c00002) ───────────────────────────────────────
select ok(atum_private.company_rollout_is_held('c1c00001-0000-4000-8000-000000000001'::uuid, null),
  'pinned Atum Review Team company c1c00001 is held');
select ok(atum_private.company_rollout_is_held(pg_temp.g('d0.company'), 'c1c00002-0000-4000-8000-000000000001'::uuid),
  'pinned reviewer principal c1c00002 is held even inside a non-held company');
select ok(not atum_private.company_rollout_is_held(pg_temp.g('d0.company'), pg_temp.g('d0.owner')),
  'non-held company + non-held actor is not held');

-- Create synthetic reviewer principal c1c00002, pinned company c1c00001, and a NEW company created by c1c00002.
insert into atum.principals(id, kind, state) values
  ('c1c00002-0000-4000-8000-000000000001'::uuid, 'human', 'active'),
  ('c1c00001-0000-4000-8000-000000000001'::uuid, 'organization', 'active'),
  ('67200000-0000-4000-8000-000000000001'::uuid, 'organization', 'active'),
  ('67200000-0000-4000-8000-000000000002'::uuid, 'human', 'active')
on conflict (id) do nothing;

insert into atum.principal_identities(principal, issuer, subject) values
  ('c1c00002-0000-4000-8000-000000000001'::uuid, 'https://company-host.invalid', 'APPREVIEW'),
  ('67200000-0000-4000-8000-000000000002'::uuid, 'https://company-host.invalid', 'MEMBERB')
on conflict do nothing;

insert into atum_private.human_matrix_users(principal, issuer, mas_user, matrix_user) values
  ('c1c00002-0000-4000-8000-000000000001'::uuid, 'https://company-host.invalid', 'APPREVIEW', '@appreview:company-host.invalid'),
  ('67200000-0000-4000-8000-000000000002'::uuid, 'https://company-host.invalid', 'MEMBERB', '@d0memberb:company-host.invalid')
on conflict do nothing;

-- Pinned Atum Review Team company row
insert into atum_private.company_workspaces(principal, issuer, display_name, created_by, owner)
values ('c1c00001-0000-4000-8000-000000000001'::uuid, 'https://company-host.invalid', 'Atum Review Team',
  'c1c00002-0000-4000-8000-000000000001'::uuid, 'c1c00002-0000-4000-8000-000000000001'::uuid);
insert into atum_private.company_funding_policy(company, enabled, task_limit, company_daily_limit_micro_protons,
  requester_daily_limit_micro_protons, revision, model_policy_digest, compute_seconds)
select 'c1c00001-0000-4000-8000-000000000001'::uuid, true, 1000, 5000, 3000, 1, model_policy_digest, compute_seconds
from atum_private.company_funding_policy where company = pg_temp.g('d0.company');

select is(pg_temp.err($$insert into atum_private.company_s2_policy(company, shared, model_alias)
  values ('c1c00001-0000-4000-8000-000000000001'::uuid, true, 'nguyet-thuc')$$),
  'company_rollout_held:app_review_hold',
  'pinned company c1c00001 cannot enable S2 policy');
select ok(not atum.company_s2_reconcile_eligible(pg_temp.g('d0.controller'), 'c1c00001-0000-4000-8000-000000000001'::uuid),
  'pinned company c1c00001 is excluded from S2 reconcile');

-- New company created by reviewer c1c00002 -> automatically held in-transaction AND survives ownership transfer!
insert into atum_private.company_workspaces(principal, issuer, display_name, created_by, owner)
values ('67200000-0000-4000-8000-000000000001'::uuid, 'https://company-host.invalid', 'Reviewer New Org',
  'c1c00002-0000-4000-8000-000000000001'::uuid, 'c1c00002-0000-4000-8000-000000000001'::uuid);
select ok(exists (select 1 from atum_private.company_rollout_holds
  where subject_kind = 'company' and subject_id = '67200000-0000-4000-8000-000000000001'::uuid and released_at is null),
  'new company created by c1c00002 is persisted in company_rollout_holds in-transaction');
-- Transfer ownership away to non-held owner: hold MUST persist!
update atum_private.company_workspaces set owner = pg_temp.g('d0.owner')
  where principal = '67200000-0000-4000-8000-000000000001'::uuid;
select ok(atum_private.company_rollout_is_held('67200000-0000-4000-8000-000000000001'::uuid, pg_temp.g('d0.owner')),
  'held company ID persists through company ownership transfer to non-held owner');

-- ── 3. Bring d0.company Shared Bot into S2 Serving & Verify Default Channel Seed ─────────────
update atum_private.company_funding_policy set task_limit = 1000, company_daily_limit_micro_protons = 20000,
  requester_daily_limit_micro_protons = 10000 where company = pg_temp.g('d0.company');
select ledger._topup(pg_temp.g('d0.company'), 500000, 's1 wallet', 's1-wallet',
  atum_private.company_ledger_accounts(pg_temp.g('d0.company')));
insert into atum_private.company_s2_policy(company, shared, retention, model_alias)
  values (pg_temp.g('d0.company'), true, 'retain_in_place', 'nguyet-thuc');
insert into atum_private.company_s2_release(plugin_revision) values ('s1-plugin');

-- Add second regular member (Member B) and reviewer (c1c00002) to the adopted company!
insert into atum_private.company_memberships(company, member, role, state, invited_by, accepted_at, admission_epoch)
values
  (pg_temp.g('d0.company'), '67200000-0000-4000-8000-000000000002'::uuid, 'member', 'active', pg_temp.g('d0.owner'), clock_timestamp(), 1),
  (pg_temp.g('d0.company'), 'c1c00002-0000-4000-8000-000000000001'::uuid, 'member', 'active', pg_temp.g('d0.owner'), clock_timestamp(), 1);
insert into atum_private.company_channel_admissions(company, channel, member, state, membership_epoch, generation)
values
  (pg_temp.g('d0.company'), pg_temp.g('d0.channel'), '67200000-0000-4000-8000-000000000002'::uuid, 'active', 1, 1),
  (pg_temp.g('d0.company'), pg_temp.g('d0.channel'), 'c1c00002-0000-4000-8000-000000000001'::uuid, 'active', 1, 1)
on conflict (company, channel, member) do nothing;
-- Reconcile default channel to include newly added active members so company_project_reader_ready_room admits it.
update atum_private.company_channel_rooms room set
  reconciled_members = atum_private.company_channel_expected_members(room.company, room.channel),
  reconciled_exclusions = atum_private.company_channel_expected_exclusions(room.company, room.channel)
where room.company = pg_temp.g('d0.company') and room.channel = pg_temp.g('d0.channel');

-- Put d0.agent into S2 serving directly via cutover row + active runtime + healthy report.
insert into atum_private.company_runtime_cutovers(
  agent, company, kind, executor, state, partition_channel, partition_room, inventory, retained_digest
)
select a.agent, a.company, 'company', a.executor, 'serving', pg_temp.g('d0.channel'), pg_temp.def_room(),
  '{}'::jsonb, repeat('a', 64)
from atum_private.company_ai_agents a where a.agent = pg_temp.g('d0.agent');

-- Verify trigger seeded the verified default channel row in company_agent_rooms!
select is((select count(*)::int from atum_private.company_agent_rooms
  where company = pg_temp.g('d0.company') and agent = pg_temp.g('d0.agent') and kind = 'channel' and status = 'open'), 1,
  'serving S2 shared bot automatically seeds one open default channel row in company_agent_rooms');

select ok(not atum_private.company_multi_room_eligible(pg_temp.g('d0.company'), pg_temp.g('d0.member')),
  'seeding alone never opts a serving predecessor into multi-room');
update atum_private.company_agent_room_manifests set admitted_at=clock_timestamp() where agent=pg_temp.g('d0.agent');
select ok(atum_private.company_multi_room_eligible(pg_temp.g('d0.company'), pg_temp.g('d0.member')),
  'regular member in adopted company is S1 multi-room eligible');
select ok(not atum_private.company_multi_room_eligible(pg_temp.g('d0.company'), 'c1c00002-0000-4000-8000-000000000001'::uuid),
  'reviewer c1c00002 joining an adopted company is NOT S1 multi-room eligible (stays on predecessor)');
select ok(atum_private.company_multi_room_eligible(pg_temp.g('d0.company'), pg_temp.g('d0.owner')),
  'joining reviewer does NOT roll the whole adopted company back');

-- Verify reviewer c1c00002 POST ensure routes strictly to predecessor 0395 (creates legacy pair identity job, zero company_agent_rooms DM row!).
select is(atum.company_private_cos_ensure('c1c00002-0000-4000-8000-000000000001'::uuid, pg_temp.g('d0.company'),
  jsonb_build_object('schemaVersion', 1, 'requestId', '67200000-0000-4000-8000-000000000100', 'action', 'ensure', 'trigger', 'dm_open'))->>'state',
  'preparing', 'reviewer joining adopted company still succeeds via predecessor ensure');
select is((select count(*)::int from atum_private.company_agent_rooms
  where member = 'c1c00002-0000-4000-8000-000000000001'::uuid), 0,
  'reviewer ensure wrote zero rows to company_agent_rooms');
select is((select count(*)::int from atum_private.company_private_cos_identity_jobs
  where company = pg_temp.g('d0.company') and member = 'c1c00002-0000-4000-8000-000000000001'::uuid), 1,
  'reviewer ensure stayed strictly on predecessor 0395 pair route');

-- Disjoint shape CHECKs on company_agent_rooms
select throws_ok(format($$insert into atum_private.company_agent_rooms(company, agent, executor, kind, channel, member, membership_incarnation, admission_epoch, status)
  select company, agent, executor, 'channel', %L, %L, gen_random_uuid(), 1, 'pending'
  from atum_private.company_ai_agents where agent = %L$$,
  pg_temp.g('d0.channel'), pg_temp.g('d0.member'), pg_temp.g('d0.agent')),
  '23514', null, 'CHECK rejects channel row carrying member/incarnation/epoch');
select throws_ok(format($$insert into atum_private.company_agent_rooms(company, agent, executor, kind, channel, member, membership_incarnation, admission_epoch, status)
  select company, agent, executor, 'dm', %L, %L, gen_random_uuid(), 1, 'pending'
  from atum_private.company_ai_agents where agent = %L$$,
  pg_temp.g('d0.channel'), pg_temp.g('d0.member'), pg_temp.g('d0.agent')),
  '23514', null, 'CHECK rejects DM row carrying channel');

-- ── 4. Private CoS Wire Adapter & Room Lifecycle (DM A = d0.member, DM B = Member B) ─────────
-- Read-only GET on uncreated DM A: zero mutations!
select set_config('s1.get_uncreated', atum.company_private_cos_read(pg_temp.g('d0.member'), pg_temp.g('d0.company'))::text, false);
select is(current_setting('s1.get_uncreated')::jsonb->>'state', 'uncreated', 'GET on uncreated S1 DM returns uncreated');
select is(current_setting('s1.get_uncreated')::jsonb->>'greetingState', 'pending', 'uncreated DM has greetingState=pending');
select is((select count(*)::int from atum_private.company_agent_rooms where kind = 'dm'), 0,
  'GET minted zero mutations on company_agent_rooms');

select matches(current_setting('s1.get_uncreated')::jsonb#>>'{pair,membershipIncarnation}',
  '^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
  'incarnation is an RFC UUID accepted by frozen protocol');
select is(atum.company_private_cos_profile_read(pg_temp.g('d0.member'),pg_temp.g('d0.company'))->'pair',
  current_setting('s1.get_uncreated')::jsonb->'pair','0648 profile and read-only room view share real admission identity');
select is(atum.company_private_cos_profile_write(pg_temp.g('d0.member'),pg_temp.g('d0.company'),jsonb_build_object(
  'schemaVersion',1,'requestId',gen_random_uuid(),'membershipIncarnation',
  current_setting('s1.get_uncreated')::jsonb#>>'{pair,membershipIncarnation}',
  'expectedRevision',1,'memberNotes','S1 private notes'))->>'memberNotes','S1 private notes',
  'the frozen profile writer accepts the room admission identity');
-- Negative tests on POST ensure: extra keys, forged actor, invalid trigger
select is(pg_temp.err(format($$select atum.company_private_cos_ensure(%L, %L, '{"schemaVersion":1,"requestId":"67200000-0000-4000-8000-000000000101","action":"ensure","trigger":"dm_open","extra":1}')$$,
  pg_temp.g('d0.member'), pg_temp.g('d0.company'))), 'matrix_invalid', 'POST ensure rejects extra keys');
select is(pg_temp.err(format($$select atum.company_private_cos_ensure(%L, %L, '{"schemaVersion":1,"requestId":"67200000-0000-4000-8000-000000000101","action":"ensure","trigger":"dm_open"}')$$,
  gen_random_uuid(), pg_temp.g('d0.company'))), 'matrix_denied', 'POST ensure rejects forged non-member actor');

-- Explicit POST ensure for Member A -> schemaVersion 2 preparing receipt with operationId!
select set_config('s1.post_a', atum.company_private_cos_ensure(pg_temp.g('d0.member'), pg_temp.g('d0.company'),
  jsonb_build_object('schemaVersion', 1, 'requestId', '67200000-0000-4000-8000-000000000101',
    'action', 'ensure', 'trigger', 'dm_open', 'locale', 'vi'))::text, false);
select is((current_setting('s1.post_a')::jsonb->>'schemaVersion') || '|' || (current_setting('s1.post_a')::jsonb->>'profile')
  || '|' || (current_setting('s1.post_a')::jsonb->>'state') || '|' || (current_setting('s1.post_a')::jsonb->>'operationId'),
  '2|atum.company-private-cos/1.1|preparing|67200000-0000-4000-8000-000000000101',
  'POST ensure returns schemaVersion 2 atum.company-private-cos/1.1 preparing receipt with operationId');
select is(current_setting('s1.post_a')::jsonb#>>'{pair,membershipIncarnation}',
  current_setting('s1.get_uncreated')::jsonb#>>'{pair,membershipIncarnation}',
  'POST ensure preserves the exact admission membershipIncarnation from GET');

-- Replay deduplication & conflicting replay rejection
select is(atum.company_private_cos_ensure(pg_temp.g('d0.member'), pg_temp.g('d0.company'),
  jsonb_build_object('schemaVersion', 1, 'requestId', '67200000-0000-4000-8000-000000000101',
    'action', 'ensure', 'trigger', 'dm_open', 'locale', 'vi')),
  current_setting('s1.post_a')::jsonb, 'exact replay returns stored preparing receipt');
select is(pg_temp.err(format($$select atum.company_private_cos_ensure(%L, %L, %L)$$,
  pg_temp.g('d0.member'), pg_temp.g('d0.company'),
  jsonb_build_object('schemaVersion', 1, 'requestId', '67200000-0000-4000-8000-000000000101',
    'action', 'ensure', 'trigger', 'first_company_visit', 'locale', 'vi'))),
  'matrix_request_conflict', 'conflicting replay with same requestId fails with conflict');

-- GET while pending & unbound returns schemaVersion 2 preparing view
select is(atum.company_private_cos_read(pg_temp.g('d0.member'), pg_temp.g('d0.company'))->>'schemaVersion', '2',
  'GET while pending/unbound returns schemaVersion 2 preparing view');

-- Claim pending DM A, verify exact Matrix v11 / marker / power levels plan
select set_config('s1.claim_a', atum.company_agent_room_claim_pending(
  pg_temp.g('d0.company'), pg_temp.g('d0.member'), '67200000-0000-4000-8000-000000000101'::uuid)::text, false);
select set_config('s1.attempt_a',current_setting('s1.claim_a')::jsonb->>'attemptId',false);
select isnt(current_setting('s1.attempt_a'), current_setting('s1.post_a')::jsonb->>'operationId',
  'Matrix marker attempt is generated independently of client replay ID');
select set_config('s1.room_key_a', current_setting('s1.claim_a')::jsonb->>'roomKey', false);
select is((current_setting('s1.claim_a')::jsonb->>'roomVersion') || '|' || (current_setting('s1.claim_a')::jsonb->>'roomType')
  || '|' || (current_setting('s1.claim_a')::jsonb#>>'{marker,content,v}')
  || '|' || (current_setting('s1.claim_a')::jsonb#>>'{powerLevels,users,@d0manager:company-host.invalid}')
  || '|' || (current_setting('s1.claim_a')::jsonb#>>'{powerLevels,users,@d0cos:company-host.invalid}')
  || '|' || (current_setting('s1.claim_a')::jsonb#>>'{powerLevels,users,@d0member:company-host.invalid}'),
  '11|io.atum.assistant|1|100|0|0',
  'claim_pending emits exact v11 io.atum.assistant, v=1 marker, manager 100, participants 0');

select is(atum.company_agent_room_claim_pending(pg_temp.g('d0.company'),pg_temp.g('d0.member'),
  '67200000-0000-4000-8000-000000000101'::uuid)->>'state','recover','replayed claim cannot create twice');
-- Recover uncertain room creation: binds canonical DM A room AND quarantines duplicate Matrix room!
select set_config('s1.rev_before_bind', (select manifest_revision::text from atum_private.company_agent_room_manifests where agent = pg_temp.g('d0.agent')), false);
select is(atum.company_agent_room_recover(
  pg_temp.g('s1.room_key_a'),
  pg_temp.g('s1.attempt_a'),
  '!s1-dm-a:company-host.invalid',
  array['!s1-dm-a-dup:company-host.invalid'],
  jsonb_build_object(
    'creatorUserId', '@d0manager:company-host.invalid',
    'roomVersion', '11', 'roomType', 'io.atum.assistant',
    'encrypted', false, 'tombstoned', false,
    'marker',current_setting('s1.claim_a')::jsonb->'marker',
    'powerLevels',current_setting('s1.claim_a')::jsonb->'powerLevels'
  )
)->>'quarantinedCount', '1', 'recover binds canonical DM A room and quarantines duplicate Matrix room');

-- GET while pending & bound returns schemaVersion 1 bound preparing view with real storage_id & shared bot!
select set_config('s1.get_prep_a', atum.company_private_cos_read(pg_temp.g('d0.member'), pg_temp.g('d0.company'))::text, false);
select is((current_setting('s1.get_prep_a')::jsonb->>'schemaVersion') || '|' || (current_setting('s1.get_prep_a')::jsonb->>'state')
  || '|' || (current_setting('s1.get_prep_a')::jsonb#>>'{binding,agentPrincipal}')
  || '|' || (current_setting('s1.get_prep_a')::jsonb#>>'{binding,agentUserId}')
  || '|' || (current_setting('s1.get_prep_a')::jsonb#>>'{binding,roomId}'),
  '1|preparing|' || current_setting('d0.agent') || '|@d0cos:company-host.invalid|!s1-dm-a:company-host.invalid',
  'GET while bound/pending returns v1 bound preparing view with shared bot identity and real room');
select is(current_setting('s1.get_prep_a')::jsonb#>>'{binding,homeId}',
  (select storage_id::text from atum_private.company_agent_rooms where id = pg_temp.g('s1.room_key_a')),
  'bound preparing view projects real scoped storage_id (no placeholder)');

-- Manifest includes bound pending DM as joinOnly=true and excludes quarantined duplicate!
select set_config('s1.manifest_1', atum.company_agent_room_manifest('d0-company-runtime')::text, false);
select ok((current_setting('s1.manifest_1')::jsonb->>'manifestRevision')::bigint > current_setting('s1.rev_before_bind')::bigint,
  'manifestRevision increments monotonically on room bind');
select is((select string_agg(r->>'roomId' || ':' || (r->>'phase') || ':' || (r->>'joinOnly'), ',' order by r->>'kind', r->>'roomId')
  from jsonb_array_elements(current_setting('s1.manifest_1')::jsonb->'rooms') r),
  pg_temp.def_room() || ':open:false,!s1-dm-a:company-host.invalid:pending:true',
  'manifest lists default channel open + bound pending DM joinOnly=true and excludes quarantined duplicate');

-- complete_open refuses incomplete proof (manager still present, pending invite > 0, encrypted, etc.)
create function pg_temp.open_proof(p_override jsonb default '{}'::jsonb, claim jsonb default current_setting('s1.claim_a')::jsonb) returns jsonb language sql as $$
  select jsonb_build_object(
    'botJoined', true, 'memberJoined', true, 'pendingInvitesCount', 0, 'joinedCount', 2,
    'managerLeft', true, 'roomVersion', '11', 'roomType', 'io.atum.assistant',
    'joinRule', 'invite', 'historyVisibility', 'joined', 'guestAccess', 'forbidden',
    'marker',claim->'marker','powerLevels',claim->'powerLevels','encrypted',false,'tombstoned',false,
    'joinedUserIds',jsonb_build_array(claim#>'{participants,0,userId}',claim#>'{participants,1,userId}')
  ) || p_override
$$;
select is(pg_temp.err(format($$select atum.company_agent_room_complete_open(%L, pg_temp.g('s1.attempt_a'), '!s1-dm-a:company-host.invalid', %L)$$,
  pg_temp.g('s1.room_key_a'), pg_temp.open_proof('{"managerLeft":false}'))), 'matrix_denied',
  'complete_open refuses while manager has not left');
select is(pg_temp.err(format($$select atum.company_agent_room_complete_open(%L, pg_temp.g('s1.attempt_a'), '!s1-dm-a:company-host.invalid', %L)$$,
  pg_temp.g('s1.room_key_a'), pg_temp.open_proof('{"pendingInvitesCount":1}'))), 'matrix_denied',
  'complete_open refuses with pending invites');
select is(pg_temp.err(format($$select atum.company_agent_room_complete_open(%L, pg_temp.g('s1.attempt_a'), '!s1-dm-a:company-host.invalid', %L)$$,
  pg_temp.g('s1.room_key_a'), pg_temp.open_proof('{"encrypted":true}'))), 'matrix_denied',
  'complete_open refuses encrypted room');
select is(pg_temp.err(format($$select atum.company_agent_room_complete_open(%L, pg_temp.g('s1.attempt_a'), '!s1-dm-a:company-host.invalid', %L)$$,
  pg_temp.g('s1.room_key_a'), pg_temp.open_proof('{"tombstoned":true}'))), 'matrix_denied',
  'complete_open refuses tombstoned room');

select is(pg_temp.err(format($$select atum.company_agent_room_complete_open(%L, pg_temp.g('s1.attempt_a'),
  '!s1-dm-a:company-host.invalid', %L)$$, pg_temp.g('s1.room_key_a'), pg_temp.open_proof(v))), 'matrix_denied',
  'complete_open rejects mismatched '||k)
from (values ('marker','{"marker":{}}'::jsonb),('power levels','{"powerLevels":{}}'::jsonb),
  ('joined identities','{"joinedUserIds":["@a:x","@b:x"]}'::jsonb), ('version','{"roomVersion":null}'::jsonb)) x(k,v);
-- Open DM A with valid proof!
select is(atum.company_agent_room_complete_open(
  pg_temp.g('s1.room_key_a'), pg_temp.g('s1.attempt_a'),
  '!s1-dm-a:company-host.invalid', pg_temp.open_proof()
)->>'status', 'open', 'complete_open opens DM A with full proof');

-- GET now returns ready; POST STILL returns schemaVersion 2 preparing receipt (never ready triple through POST)!
select is(atum.company_private_cos_read(pg_temp.g('d0.member'), pg_temp.g('d0.company'))->>'state', 'ready',
  'GET on opened DM A returns ready view');
select is(atum.company_private_cos_ensure(pg_temp.g('d0.member'), pg_temp.g('d0.company'),
  jsonb_build_object('schemaVersion', 1, 'requestId', '67200000-0000-4000-8000-000000000102',
    'action', 'ensure', 'trigger', 'dm_open'))->>'state', 'preparing',
  'POST ensure on already-open DM still returns schemaVersion 2 preparing receipt (never ready triple)');

-- Ensure and open DM B for Member B on the SAME shared company bot!
select atum.company_private_cos_ensure('67200000-0000-4000-8000-000000000002'::uuid, pg_temp.g('d0.company'),
  jsonb_build_object('schemaVersion', 1, 'requestId', '67200000-0000-4000-8000-000000000201',
    'action', 'ensure', 'trigger', 'dm_open'));
select set_config('s1.room_key_b', (select id::text from atum_private.company_agent_rooms
  where company = pg_temp.g('d0.company') and member = '67200000-0000-4000-8000-000000000002'::uuid and kind = 'dm' and status = 'pending'), false);
select is(pg_temp.err(format($$select atum.company_agent_room_complete_open(%L,'67200000-0000-4000-8000-000000000201',
  '!s1-dm-b:company-host.invalid',%L)$$,pg_temp.g('s1.room_key_b'),pg_temp.open_proof())),
  'matrix_denied','cannot open without claimed and creator-verified binding');
select set_config('s1.claim_b',atum.company_agent_room_claim_pending(pg_temp.g('d0.company'),'67200000-0000-4000-8000-000000000002',
  '67200000-0000-4000-8000-000000000201')::text,false);
select set_config('s1.attempt_b',current_setting('s1.claim_b')::jsonb->>'attemptId',false);
select atum.company_agent_room_bind_pending(pg_temp.g('s1.room_key_b'),pg_temp.g('s1.attempt_b'),
  '!s1-dm-b:company-host.invalid',jsonb_build_object('creatorUserId','@d0manager:company-host.invalid',
    'roomVersion','11','roomType','io.atum.assistant','encrypted',false,'tombstoned',false,
    'marker',current_setting('s1.claim_b')::jsonb->'marker',
    'powerLevels',current_setting('s1.claim_b')::jsonb->'powerLevels'));
select is(atum.company_agent_room_complete_open(
  pg_temp.g('s1.room_key_b'), pg_temp.g('s1.attempt_b'),
  '!s1-dm-b:company-host.invalid', pg_temp.open_proof('{}',current_setting('s1.claim_b')::jsonb)
)->>'status', 'open', 'DM B opened on the same shared company bot');

-- ── 5. Multi-Room Simultaneous Open Turns, Readers, Health & Board Gate ──────────────────────
select ok(not atum_private.company_s2_health_rooms_valid(pg_temp.g('d0.agent'),pg_temp.def_room(),
  pg_temp.def_room(),array[pg_temp.def_room()],array['!s1-dm-a:company-host.invalid']),
  'missing open room or open room only invited cannot be healthy');
select is(pg_temp.err($$select atum.company_s2_health_report('d0-company-runtime',jsonb_build_object(
  'schemaVersion',1,'healthy',true,'pluginRevision','s1-plugin','imageLabel',true,
  'joinedRooms',(select jsonb_agg('!r'||i||':x') from generate_series(1,256) i),
  'pendingInvites','[]'::jsonb,'containerStartedAt',clock_timestamp()))$$),
  'matrix_invalid:health_room_overflow','a v1 list at the truncation boundary requires v2');
-- Report healthy across default channel + DM A + DM B (v1 AND v2 complete!)
select is(atum.company_s2_health_report('d0-company-runtime', jsonb_build_object(
  'schemaVersion', 2, 'complete', true, 'healthy', true, 'pluginRevision', 's1-plugin', 'imageLabel', true,
  'joinedRooms', jsonb_build_array(pg_temp.def_room(), '!s1-dm-a:company-host.invalid', '!s1-dm-b:company-host.invalid'),
  'pendingInvites', '[]'::jsonb, 'containerStartedAt', clock_timestamp() - interval '1 minute'
)), '{"schemaVersion": 1, "recorded": true, "restartPending": false, "outsidePartition": false}'::jsonb,
  'v2 complete health report accepts channel + open DM A + open DM B');
select is(pg_temp.err($$select atum.company_s2_health_report('d0-company-runtime', jsonb_build_object(
  'schemaVersion', 2, 'complete', false, 'healthy', true, 'pluginRevision', 's1-plugin', 'imageLabel', true,
  'joinedRooms', jsonb_build_array(pg_temp.def_room()), 'pendingInvites', '[]'::jsonb,
  'containerStartedAt', clock_timestamp() - interval '1 minute'))$$), 'matrix_invalid',
  'v2 health report with complete=false is rejected (never accepts truncated list)');
select is(pg_temp.probe('', $$select atum.company_s2_health_report('d0-company-runtime', jsonb_build_object(
  'schemaVersion', 2, 'complete', true, 'healthy', true, 'pluginRevision', 's1-plugin', 'imageLabel', true,
  'joinedRooms', jsonb_build_array(pg_temp.def_room(), '!s1-dm-a:company-host.invalid', '!s1-dm-a-dup:company-host.invalid'),
  'pendingInvites', '[]'::jsonb, 'containerStartedAt', clock_timestamp() - interval '1 minute'))->>'outsidePartition'$$), 'true',
  'joining a quarantined room triggers outsidePartition=true');

-- Readers: v1 channel vs v2 DM A vs v2 DM B
select is(atum.company_turn_readers('d0-company-runtime', pg_temp.def_room())->>'audience', 'company',
  'company_turn_readers resolves default channel as audience=company (v1)');
select set_config('s1.readers_a', atum.company_turn_readers('d0-company-runtime', '!s1-dm-a:company-host.invalid')::text, false);
select is((current_setting('s1.readers_a')::jsonb->>'schemaVersion') || '|'
  || (current_setting('s1.readers_a')::jsonb->>'audience') || '|'
  || (current_setting('s1.readers_a')::jsonb->>'memberPrincipal') || '|'
  || (current_setting('s1.readers_a')::jsonb->>'memberUserId') || '|'
  || (current_setting('s1.readers_a')::jsonb->>'roomKey'),
  '2|member|' || current_setting('d0.member') || '|@d0member:company-host.invalid|' || current_setting('s1.room_key_a'),
  'company_turn_readers resolves DM A as v2 member scope with exact memberPrincipal and roomKey');
select is(pg_temp.err($$select atum.company_turn_readers('d0-company-runtime', '!s1-dm-a-dup:company-host.invalid')$$),
  'matrix_denied', 'company_turn_readers refuses quarantined room');

-- Simultaneous open turns: channel + DM A + DM B all OPEN at the SAME time on ONE shared agent!
create function pg_temp.csrc_s1(p_member uuid) returns jsonb language sql as $$
  select jsonb_build_object('channelId', pg_temp.g('d0.channel'), 'memberPrincipal', p_member,
    'admissionGeneration', (select a.generation from atum_private.company_channel_admissions a
      where a.company = pg_temp.g('d0.company') and a.channel = pg_temp.g('d0.channel') and a.member = p_member),
    'channelGeneration', (select ch.generation from atum_private.company_channels ch where ch.id = pg_temp.g('d0.channel')),
    'threadRootEventId', '$s1root', 'readersProved', true, 'originServerTs', pg_temp.now_ms()) $$;
create function pg_temp.dmsrc(p_room_key uuid, p_member uuid) returns jsonb language sql as $$
  select jsonb_build_object('memberPrincipal', p_member, 'readersProved', true, 'originServerTs', pg_temp.now_ms(),
    'roomKey', r.id, 'roomRevision', r.room_revision, 'contextEpoch', r.context_epoch, 'membershipEpoch',r.admission_epoch)
  from atum_private.company_agent_rooms r where r.id = p_room_key $$;

select is(pg_temp.err(format($$select atum.company_turn('d0-company-runtime','!s1-dm-a:company-host.invalid',
  '$wrong-scope',%L,'reserve',%L)$$,pg_temp.dmsrc(pg_temp.g('s1.room_key_a'),pg_temp.g('d0.member'))
  - 'roomKey' - 'roomRevision' - 'contextEpoch' - 'membershipEpoch',jsonb_build_object('capabilityDigest',pg_temp.dig('wrong-scope')))),
  'matrix_denied','a multi-room DM never accepts a legacy scope-free proof');
select is(atum.company_turn('d0-company-runtime', pg_temp.def_room(), '$ch1', pg_temp.csrc_s1(pg_temp.g('d0.owner')), 'reserve',
  jsonb_build_object('capabilityDigest', pg_temp.dig('s1-cap-ch1'))),
  '{"state": "reserved", "thread": "$s1root"}'::jsonb, 'Channel turn opens on shared bot');
select is(atum.company_turn('d0-company-runtime', '!s1-dm-a:company-host.invalid', '$dma1',
  pg_temp.dmsrc(pg_temp.g('s1.room_key_a'), pg_temp.g('d0.member')), 'reserve',
  jsonb_build_object('capabilityDigest', pg_temp.dig('s1-cap-dma1'))),
  '{"state": "reserved"}'::jsonb, 'DM A opens simultaneously on the same shared bot without false busy');
select is(atum.company_turn('d0-company-runtime', '!s1-dm-b:company-host.invalid', '$dmb1',
  pg_temp.dmsrc(pg_temp.g('s1.room_key_b'), '67200000-0000-4000-8000-000000000002'::uuid), 'reserve',
  jsonb_build_object('capabilityDigest', pg_temp.dig('s1-cap-dmb1'))),
  '{"state": "reserved"}'::jsonb, 'DM B opens simultaneously alongside Channel + DM A without false busy');
select is((select count(*)::int from atum_private.company_turns where agent = pg_temp.g('d0.agent') and state = 'open'), 3,
  'three simultaneous open turns exist across channel + DM A + DM B on one shared agent');

select is(pg_temp.probe($$select atum.company_turn_model_reserve(pg_temp.dig('s1-cap-dma1'),'s1-call','nguyet-thuc',10);
  insert into atum_private.company_rollout_holds(subject_kind,subject_id,hold_reason)
    values ('principal',pg_temp.g('d0.member'),'test')$$,
  $$select atum.company_turn_model_dispatched((select id from atum_private.company_turns where event='$dma1'),
    's1-call')->>'state'$$),'denied','a lost DM grant between allocation and dispatch refuses the call');
select is(pg_temp.err(format($$select atum.company_turn('d0-company-runtime','!s1-dm-a:company-host.invalid',
  '$old-epoch',%L,'reserve',%L)$$,pg_temp.dmsrc(pg_temp.g('s1.room_key_a'),pg_temp.g('d0.member'))
  || '{"membershipEpoch":9999}'::jsonb,jsonb_build_object('capabilityDigest',pg_temp.dig('old-epoch')))),
  'matrix_denied','stale membership epoch cannot reserve a DM turn');
-- Same-room serialization STILL returns busy!
select is(atum.company_turn('d0-company-runtime', '!s1-dm-a:company-host.invalid', '$dma2',
  pg_temp.dmsrc(pg_temp.g('s1.room_key_a'), pg_temp.g('d0.member')), 'reserve',
  jsonb_build_object('capabilityDigest', pg_temp.dig('s1-cap-dma2'))),
  '{"state": "busy", "noticeKind": "busy"}'::jsonb, 'second event in DM A serializes with busy');
select is(atum.company_turn('d0-company-runtime', pg_temp.def_room(), '$ch2', pg_temp.csrc_s1(pg_temp.g('d0.member')), 'reserve',
  jsonb_build_object('capabilityDigest', pg_temp.dig('s1-cap-ch2'))),
  '{"state": "busy", "noticeKind": "busy"}'::jsonb, 'second event in default channel serializes with busy');

-- Wrong sender in DM A (owner trying to send in Member A's DM) is refused!
select is(pg_temp.err(format($$select atum.company_turn('d0-company-runtime', '!s1-dm-a:company-host.invalid', '$dma-wrong', %L, 'reserve', %L)$$,
  pg_temp.dmsrc(pg_temp.g('s1.room_key_a'), pg_temp.g('d0.member')) || jsonb_build_object('memberPrincipal', pg_temp.g('d0.owner')),
  jsonb_build_object('capabilityDigest', pg_temp.dig('s1-cap-wrong')))), 'matrix_denied',
  'DM A rejects foreign sender principal (even company owner)');

-- Channel board task gate admits channel turn and REFUSES DM turn!
select ok(atum_private.company_s2_owner_turn_current(atum.company_host_binding('d0-company-runtime'),
  jsonb_build_object('room', pg_temp.def_room(), 'event', '$ch1'),
  jsonb_build_object('capabilityDigest', pg_temp.dig('s1-cap-ch1'), 'memberPrincipal', pg_temp.g('d0.owner'))),
  'channel board task gate admits open channel turn');
select ok(not atum_private.company_s2_owner_turn_current(atum.company_host_binding('d0-company-runtime'),
  jsonb_build_object('room', '!s1-dm-a:company-host.invalid', 'event', '$dma1'),
  jsonb_build_object('capabilityDigest', pg_temp.dig('s1-cap-dma1'), 'memberPrincipal', pg_temp.g('d0.member'))),
  'channel board task gate refuses DM turn');

-- ── 6. GBrain (0659) Isolation Guard ─────────────────────────────────────────────────────────
insert into atum_private.company_s2_markers(marker) values ('b0') on conflict do nothing;
update atum_private.company_s2_policy set brain = true where company = pg_temp.g('d0.company');
insert into atum_private.company_brain_instances(company, computer, state, edge_port, observed_at, manifest_revision, index_revision)
select pg_temp.g('d0.company'), r.computer, 'active', 33072, clock_timestamp(), 1, 1
from atum_private.agent_runtime r where r.agent = pg_temp.g('d0.agent');
insert into atum_private.company_brain_files(company, file_id, resource, path, revision, etag, size, sha256, state,
  changed_manifest_revision, indexed_revision, indexed_sha256, index_revision)
values (pg_temp.g('d0.company'), '67200000-0000-4000-8000-000000000901'::uuid, 'res-1', 'notes.md', 1, 'e1', 10,
  repeat('b', 64), 'current', 1, 1, repeat('b', 64), 1);

create function pg_temp.brain_hit(p_extra jsonb default '{}'::jsonb) returns text language sql as $bf$
  select pg_temp.probe('', format(
    $q$select atum.host_company_brain(%L, %L, %L, %L, 'record_retrieval', %L)::text$q$,
    r.computer, r.incarnation, pg_temp.dig('d0-host-secret'), r.owner,
    jsonb_build_object(
      'bindingGeneration', 1, 'restrictionEpoch', 0, 'request', gen_random_uuid(),
      'binding', jsonb_build_object('agent', r.agent, 'audience', 'company', 'audienceId', r.owner,
        'generation', r.generation, 'computer', r.computer, 'incarnation', r.incarnation, 'membershipIncarnation', null),
      'hits', jsonb_build_array(jsonb_build_object('fileId', '67200000-0000-4000-8000-000000000901',
        'revision', 1, 'sha256', repeat('b', 64), 'indexRevision', 1))
    ) || p_extra
  ))
  from atum_private.agent_runtime r where r.agent = pg_temp.g('d0.agent')
$bf$;

select is(pg_temp.brain_hit(), 'ERR:brain_client_revoked',
  '0659 guard: multi-room shared bot withholds unproved owner-inherited GBrain grant');
select is(pg_temp.probe('', format(
    $$select atum.host_company_brain_turn_retrieval(%L, %L, %L, %L, %L, %L)::text$$,
    r.computer, r.incarnation, pg_temp.dig('d0-host-secret'), r.owner, pg_temp.dig(probe.cap),
    jsonb_build_object(
      'bindingGeneration', 1, 'restrictionEpoch', 0, 'request', gen_random_uuid(),
      'room', probe.room,
      'binding', jsonb_build_object('agent', r.agent, 'audience', 'company', 'audienceId', r.owner,
        'generation', r.generation, 'computer', r.computer, 'incarnation', r.incarnation, 'membershipIncarnation', null),
      'hits', jsonb_build_array(jsonb_build_object('fileId', '67200000-0000-4000-8000-000000000901',
        'revision', 1, 'sha256', repeat('b', 64), 'indexRevision', probe.rev))
    )
  )), probe.expected, probe.label)
from atum_private.agent_runtime r cross join (values
  ('s1-cap-dma1','!s1-dm-a:company-host.invalid',1,'ERR:brain_client_revoked','broker denies DM capability'),
  ('s1-cap-ch1','!s1-dm-a:company-host.invalid',1,'ERR:brain_client_revoked','broker denies channel capability in DM'),
  ('s1-cap-ch1',pg_temp.def_room(),2,'{"released": []}','broker withholds stale file revision'),
  ('s1-cap-ch1',pg_temp.def_room(),1,'{"released": ["67200000-0000-4000-8000-000000000901"]}',
    'broker admits proved current channel and indexed revision')
) probe(cap,room,rev,expected,label) where r.agent = pg_temp.g('d0.agent');

-- Real SQL bytes for the optional native Shell seam.
select 'S1_WIRE '||jsonb_build_object(
 'uncreated',current_setting('s1.get_uncreated')::jsonb,
 'accepted',current_setting('s1.post_a')::jsonb,
 'bound',current_setting('s1.get_prep_a')::jsonb,
 'ready',atum.company_private_cos_read(pg_temp.g('d0.member'),pg_temp.g('d0.company')),
 'readers',atum.company_turn_readers('d0-company-runtime','!s1-dm-a:company-host.invalid'),
 'manifest',atum.company_agent_room_manifest('d0-company-runtime'))::text;

-- ── 7. Departure, Rejoin, Shared Bot Survival & MAS-Confirmed Account Deletion Erasure ───────
-- Member A departs: in the SAME transaction DM A transitions to closing, DM A open turn cancels,
-- DM A drops from manifest, while DM B, default channel, and shared bot stay 100% alive!
select set_config('s1.rev_before_depart', (select manifest_revision::text from atum_private.company_agent_room_manifests where agent = pg_temp.g('d0.agent')), false);
update atum_private.company_memberships set state = 'removed'
  where company = pg_temp.g('d0.company') and member = pg_temp.g('d0.member');

select is((select status || '|' || greeting_state || '|' || (retired_at is not null)::text || '|' || (purge_at = retired_at + interval '30 days')::text
  from atum_private.company_agent_rooms where id = pg_temp.g('s1.room_key_a')),
  'closing|retired|true|true', 'member departure immediately closes/tombstones DM A with 30-day purge_at');
select is((select state || '|' || disposition || '|' || cancel_reason from atum_private.company_turns where event = '$dma1'),
  'closing|cancelled|membership_revoked', 'member departure cancels DM A open turn in the same transaction');
select is((select state || '|' || disposition from atum_private.company_turns where event = '$dmb1'),
  'open|pending', 'member A departure leaves member B open DM turn completely untouched');
select is((select a.enabled::text || '|' || a.state || '|' || c.state
  from atum_private.company_ai_agents a join atum_private.company_runtime_cutovers c on c.agent = a.agent
  where a.agent = pg_temp.g('d0.agent')), 'true|ready|serving',
  'member A departure NEVER revokes, pauses, or erases the shared company bot');
select is((select count(*)::int from jsonb_array_elements(atum.company_agent_room_manifest('d0-company-runtime')->'rooms') r
  where r->>'roomId' = '!s1-dm-a:company-host.invalid'), 0,
  'departed member DM A immediately disappears from room manifest');
select ok((atum.company_agent_room_manifest('d0-company-runtime')->>'manifestRevision')::bigint > current_setting('s1.rev_before_depart')::bigint,
  'departure bumps manifestRevision');
select is((select state from atum_private.company_agent_room_erasures where room_key = pg_temp.g('s1.room_key_a')),
  'scheduled', 'departure creates scheduled erasure row for DM A');

-- Settle DM A's closed turn (liability settles even after room closure!), plus channel and DM B turns.
select is(atum.company_turn('d0-company-runtime', '!s1-dm-a:company-host.invalid', '$dma1', null, 'settle',
  jsonb_build_object('capabilityDigest', pg_temp.dig('s1-cap-dma1'), 'answered', true)),
  '{"state": "settled", "publication": "none"}'::jsonb,
  'departed DM A turn settles cleanly after room closure without authorizing publication');
select is(atum.company_turn('d0-company-runtime', pg_temp.def_room(), '$ch1', null, 'settle',
  jsonb_build_object('capabilityDigest', pg_temp.dig('s1-cap-ch1'), 'answered', true))->>'publication', 'reply',
  'channel turn settles normally');
select is(atum.company_turn('d0-company-runtime', '!s1-dm-b:company-host.invalid', '$dmb1', null, 'settle',
  jsonb_build_object('capabilityDigest', pg_temp.dig('s1-cap-dmb1'), 'answered', true))->>'publication', 'reply',
  'DM B turn settles normally');

-- Admin spend aggregates DM turns per member with zero DM content!
select ok(exists (
  select 1 from jsonb_array_elements(atum.company_private_cos_spend(pg_temp.g('d0.owner'), pg_temp.g('d0.company'), current_date)->'totals') x
  where x->>'memberPrincipal' = '67200000-0000-4000-8000-000000000002' and (x->>'runCount')::int = 1
), 'company_private_cos_spend aggregates S1 DM turn spend per member with zero content');

-- Verify bot_left transitions DM A from closing -> closed.
select is(atum.company_agent_room_bot_left(pg_temp.g('s1.room_key_a'),
  jsonb_build_object('botLeft', true, 'observedAt', clock_timestamp()))->>'status', 'closed',
  'bot_left transitions closing DM A to closed');

-- Delayed complete_open on departed incarnation is refused (cannot revive departed membership).
select is(pg_temp.err(format($$select atum.company_agent_room_complete_open(%L, pg_temp.g('s1.attempt_a'), '!s1-dm-a:company-host.invalid', %L)$$,
  pg_temp.g('s1.room_key_a'), pg_temp.open_proof())), 'matrix_denied',
  'delayed complete_open cannot revive departed DM incarnation');

-- Member A rejoins with bumped admission_epoch -> fresh uncreated incarnation, fresh storage_id, fresh room!
update atum_private.company_memberships set state = 'active', admission_epoch = admission_epoch + 1
  where company = pg_temp.g('d0.company') and member = pg_temp.g('d0.member');
select set_config('s1.rejoin_get', atum.company_private_cos_read(pg_temp.g('d0.member'), pg_temp.g('d0.company'))::text, false);
select is(current_setting('s1.rejoin_get')::jsonb->>'state', 'uncreated', 'rejoined member starts uncreated');
select isnt(current_setting('s1.rejoin_get')::jsonb#>>'{pair,membershipIncarnation}',
  current_setting('s1.get_uncreated')::jsonb#>>'{pair,membershipIncarnation}',
  'rejoin mints a fresh membershipIncarnation');
-- Stale replay of old requestId after rejoin is rejected!
select is(pg_temp.err(format($$select atum.company_private_cos_ensure(%L, %L, %L)$$,
  pg_temp.g('d0.member'), pg_temp.g('d0.company'),
  jsonb_build_object('schemaVersion', 1, 'requestId', '67200000-0000-4000-8000-000000000101',
    'action', 'ensure', 'trigger', 'dm_open', 'locale', 'vi'))), 'matrix_request_conflict',
  'reusing old requestId after rejoin is rejected as stale incarnation conflict');
-- New ensure on rejoin creates fresh room & fresh storage_id!
select atum.company_private_cos_ensure(pg_temp.g('d0.member'), pg_temp.g('d0.company'),
  jsonb_build_object('schemaVersion', 1, 'requestId', '67200000-0000-4000-8000-000000000301',
    'action', 'ensure', 'trigger', 'dm_open'));
select set_config('s1.room_key_a2', (select id::text from atum_private.company_agent_rooms
  where company = pg_temp.g('d0.company') and member = pg_temp.g('d0.member') and status = 'pending'), false);
select isnt(
  (select storage_id from atum_private.company_agent_rooms where id = pg_temp.g('s1.room_key_a2')),
  (select storage_id from atum_private.company_agent_rooms where id = pg_temp.g('s1.room_key_a')),
  'rejoin creates a fresh storage_id distinct from retired incarnation');

-- Account deletion capture + MAS-confirmed deletion deadline (`greatest(retired_at, least(purge_at, completes_by - 14d))`)
-- Before 30 days and without MAS-confirmed deletion, DM A is NOT claimable.
select is(jsonb_array_length(atum.company_agent_room_erasure_claim('erasure-worker-1')->'items'), 0,
  'ordinary retired DM is not claimable before 30-day purge_at');

-- Create an accepted, MAS-confirmed account deletion request for Member A whose completes_by is 10 days from now
-- (so completes_by - 14 days is in the past -> due_at = greatest(retired_at, completes_by - 14d) <= now!).
insert into atum_private.account_deletion_requests(
  id, principal, idempotency_key, body_digest, recovery_bearer_hash,
  status_token_hash, mas_subject, completes_by, apple_code_presented
)
select '67200000-0000-4000-8000-000000000999'::uuid, pg_temp.g('d0.member'), 's1-del', repeat('a', 64),
  repeat('c', 64), repeat('b', 64), subject, clock_timestamp() + interval '10 days', false
from atum.principal_identities where principal = pg_temp.g('d0.member');
update atum.principals set state = 'deleting' where id = pg_temp.g('d0.member');
select atum.account_deletion_confirm_lock('67200000-0000-4000-8000-000000000999'::uuid, repeat('b', 64));

select ok(exists (
  select 1 from atum_private.account_deletion_scopes
  where request = '67200000-0000-4000-8000-000000000999'::uuid
    and array[pg_temp.g('s1.room_key_a'), pg_temp.g('s1.room_key_a2')] <@ agent_rooms
), 'account_deletion_capture captures every DM room incarnation (closed and pending)');

-- Claim due erasure for DM A via MAS-confirmed deletion deadline!
select set_config('s1.erasure_claim', atum.company_agent_room_erasure_claim('erasure-worker-1')::text, false);
select is(jsonb_array_length(current_setting('s1.erasure_claim')::jsonb->'items'), 3,
  'MAS-confirmed deletion claims retired, duplicate quarantine and pending rejoin inside 14-day margin');
select set_config('s1.claim_id', (select item->>'claimId' from jsonb_array_elements(current_setting('s1.erasure_claim')::jsonb->'items') item
  where item->>'roomKey'=current_setting('s1.room_key_a')), false);

-- Incomplete evidence is refused; full verified receipt completes erasure!
select is(pg_temp.err(format($$select atum.company_agent_room_erasure_complete(%L, %L, '{"hostPlacementsVerified":true}')$$,
  pg_temp.g('s1.room_key_a'), pg_temp.g('s1.claim_id'))), 'matrix_invalid',
  'erasure_complete refuses incomplete evidence');
select is(atum.company_agent_room_erasure_complete(
  pg_temp.g('s1.room_key_a'),
  pg_temp.g('s1.claim_id'),
  jsonb_build_object(
    'hostPlacementsVerified', true,
    'walIndexesVerified', true,
    'mediaJournalsCachesVerified', true,
    'pendingSendsDrained', true,
    'workLocalStateVerified', true,
    'backupsRestoresFenced', true,
    'botLeftVerified', true,
    'synapseRetentionTracked', true,
    'observedAt', clock_timestamp()
  )
)->>'state', 'verified_complete', 'erasure_complete marks DM A verified_complete with full receipt');
select is((select (purged_at is not null)::text || '|' || account_deletion_scheduled_request::text
  from atum_private.company_agent_rooms where id = pg_temp.g('s1.room_key_a')),
  'true|67200000-0000-4000-8000-000000000999',
  'DM A records purged_at and account_deletion_scheduled_request');

select * from finish();
rollback;
