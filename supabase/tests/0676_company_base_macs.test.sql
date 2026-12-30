-- REQ-TEAMSPACE-SIMPLE-BASE-01 · Slice S3 · pgTAP Suite for Migration 0676
-- Run through scripts/run-model-policy-pgtap.sh (which passes stripped base_down and base_up)
-- or standalone via psql.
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
  'atum_private.company_base_macs',
  'atum_private.company_base_mac_tombstones',
  'atum_private.company_base_mac_nonces',
  'atum_private.company_base_mac_grants'
]) t;

select ok(
  not has_table_privilege(r, t, 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
    and not has_any_column_privilege(r, t, 'SELECT,INSERT,UPDATE,REFERENCES'),
  r || ' has zero privileges on ' || t
)
from unnest(array['public', 'anon', 'authenticated', 'service_role', 'ledger_service', 'atum_drive_ingress']) r,
  unnest(array[
    'atum_private.company_base_macs',
    'atum_private.company_base_mac_tombstones',
    'atum_private.company_base_mac_nonces',
    'atum_private.company_base_mac_grants'
  ]) t;

create temp table rpcs_0676(signature text, is_private boolean);
insert into rpcs_0676 values
  ('atum.company_base_mac_status(uuid,uuid,integer)', false),
  ('atum.company_base_mac_set(uuid,uuid,jsonb,jsonb,text,text,integer)', false),
  ('atum.company_base_mac_clear(uuid,uuid,bigint)', false),
  ('atum.company_base_mac_heartbeat(uuid,uuid,uuid,integer,bigint,text)', false),
  ('atum.company_base_mac_grant_mint(uuid,uuid,uuid,bigint,text,text,text,integer,uuid,integer)', false),
  ('atum.company_base_mac_grant_redeem(text,uuid,uuid,uuid,bigint,uuid,bigint,text,text,integer)', false),
  ('atum.company_base_mac_grant_revoke(uuid,uuid,text)', false),
  ('atum.company_base_mac_grant_check(uuid,uuid,bigint,integer)', false),
  ('atum_private.company_base_mac_turn_allowed(uuid,uuid,uuid,uuid,bigint,uuid)', true),
  ('atum_private.company_base_mac_guard_wallet()', true),
  ('atum_private.company_base_mac_ts(timestamptz)', true),
  ('atum_private.company_base_mac_role(uuid,uuid,boolean)', true),
  ('atum_private.company_base_mac_status_json(uuid,atum_private.company_base_macs,integer)', true),
  ('atum_private.company_base_mac_revoke_internal(uuid,text,uuid)', true),
  ('atum_private.company_base_mac_on_membership_change()', true),
  ('atum_private.company_base_mac_on_workspace_change()', true),
  ('atum_private.company_base_mac_on_device_change()', true),
  ('atum_private.company_base_mac_on_principal_delete()', true);

select ok(
  (select prosecdef and proconfig = array['search_path=""']
   from pg_proc where oid = signature::regprocedure),
  signature || ' is SECURITY DEFINER with SET search_path = empty'
)
from rpcs_0676 order by signature;

select ok(
  not has_function_privilege(r, signature, 'EXECUTE'),
  r || ' cannot execute ' || signature
)
from rpcs_0676,
  unnest(array['public', 'anon', 'authenticated', 'ledger_service', 'atum_drive_ingress']) r
order by signature, r;

select is(
  has_function_privilege('service_role', signature, 'EXECUTE'),
  not is_private,
  'service_role execute on ' || signature || ' matches public/private split'
)
from rpcs_0676 order by signature;

select ok(
  not exists (
    select 1 from pg_proc p
    join rpcs_0676 r on p.oid = r.signature::regprocedure
    where p.prosrc ~* '(sha224|sha256|sha384|sha512|md5|digest|hmac|pgp_[a-z_]*)\s*\('
  ),
  'zero 0676 functions hash or call pgcrypto (0028 allowlist intact)'
);

-- ── 2. Fixtures ──────────────────────────────────────────────────────────────────────────────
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
select current_setting('d0.owner') as owner_id,
  current_setting('d0.company') as comp_a, current_setting('d0.agent') as agent_a,
  atum.matrix_resolve_principal('https://auth.atumplatform.com/', 'BaseMacAdmin0676')->>'principal' as admin_id,
  atum.matrix_resolve_principal('https://auth.atumplatform.com/', 'BaseMacMember0676')->>'principal' as member_id,
  atum.matrix_resolve_principal('https://auth.atumplatform.com/', 'BaseMacOutsider0676')->>'principal' as outsider_id
\gset

\set held_reviewer 'c1c00002-0000-4000-8000-000000000001'
\set held_company  'c1c00001-0000-4000-8000-000000000001'
\set comp_b        '06760000-0000-4000-8000-00000000c002'
\set room_inc_a    '06760000-0000-4000-8000-00000000b001'
\set mac_owner     '06760000-0000-4000-8000-00000000d001'
\set mac_admin     '06760000-0000-4000-8000-00000000d002'
\set mac_revoked   '06760000-0000-4000-8000-00000000d003'
\set mac_held      '06760000-0000-4000-8000-00000000d004'
\set env_owner     '06760000-0000-4000-8000-00000000e001'
\set env_admin     '06760000-0000-4000-8000-00000000e002'

insert into atum.principals(id, kind, state) values
  (:'held_reviewer', 'human', 'active'),
  (:'held_company', 'organization', 'active'),
  (:'comp_b', 'organization', 'active')
on conflict (id) do update set state = 'active';

insert into atum_private.company_workspaces(principal, issuer, display_name, created_by, owner)
values
  (:'comp_b', 'https://auth.atumplatform.com/', 'Base Mac Co B', :'owner_id', :'owner_id'),
  (:'held_company', 'https://auth.atumplatform.com/', 'Atum Review Team', :'held_reviewer', :'held_reviewer')
on conflict (principal) do nothing;

insert into atum_private.company_memberships(company, member, role, state, invited_by, accepted_at, admission_epoch)
values
  (:'comp_a', :'admin_id', 'admin', 'active', :'owner_id', clock_timestamp(), 1),
  (:'comp_a', :'member_id', 'member', 'active', :'owner_id', clock_timestamp(), 1),
  (:'comp_a', :'held_reviewer', 'admin', 'active', :'owner_id', clock_timestamp(), 1),
  (:'comp_b', :'owner_id', 'admin', 'active', :'owner_id', clock_timestamp(), 1),
  (:'held_company', :'held_reviewer', 'admin', 'active', :'held_reviewer', clock_timestamp(), 1),
  (:'held_company', :'owner_id', 'admin', 'active', :'held_reviewer', clock_timestamp(), 1)
on conflict (company, member) do nothing;

with dev_seed(id, owner_id, label, dev_state, ep) as (values
  (:'mac_owner'::uuid, :'owner_id'::uuid, 'Owner Mac', 'active', 2),
  (:'mac_admin'::uuid, :'admin_id'::uuid, 'Admin Mac', 'active', 3),
  (:'mac_revoked'::uuid, :'owner_id'::uuid, 'Revoked Mac', 'revoked', 1),
  (:'mac_held'::uuid, :'held_reviewer'::uuid, 'Held Mac', 'active', 1)
), keys as (
  select *, extensions.gen_random_bytes(91) as id_spki, extensions.gen_random_bytes(91) as ap_spki
  from dev_seed
)
insert into atum_private.device_services(
  device_service_id, owner_principal, display_name, platform, os_version,
  identity_key_spki, identity_key_id, approval_key_spki, approval_key_id,
  matrix_user_id, matrix_device_id, matrix_fingerprint, enrollment_epoch,
  scopes, pinned_controller_keys, state, revoked_at, revoke_seq
)
select
  id, owner_id, label, 'macos', '15.3',
  id_spki, atum_private.key_id(id_spki), ap_spki, atum_private.key_id(ap_spki),
  '@dev0676:atumplatform.com', 'DEV0676_' || replace(label, ' ', '_'), repeat('F', 43), ep,
  array['terminal'], array[repeat('K', 43)], dev_state,
  case when dev_state = 'revoked' then clock_timestamp() end,
  case when dev_state = 'revoked' then 1 else 0 end
from keys;

-- Seed a personal work_routes row for mac_owner so we can assert 0592/0646 remain untouched.
insert into atum_private.work_routes(device_service_id, enrollment_epoch, route_epoch, socket_path)
values (:'mac_owner', 2, 1, '/Users/nm/.atum/w/00000000d001/g');

select
  (select identity_key_id from atum_private.device_services where device_service_id = :'mac_owner') as owner_key_id,
  (select identity_key_id from atum_private.device_services where device_service_id = :'mac_admin') as admin_key_id,
  (select identity_key_id from atum_private.device_services where device_service_id = :'mac_revoked') as revoked_key_id,
  (select identity_key_id from atum_private.device_services where device_service_id = :'mac_held') as held_key_id
\gset

create function pg_temp.make_set_input(
  p_dev uuid, p_enr_id text, p_enr_epoch integer, p_env uuid,
  p_endpoint text, p_expected bigint, p_exp_offset_sec integer default 86400
) returns jsonb language sql as $$
  select jsonb_build_object(
    'deviceServiceId', p_dev,
    'enrollmentId', p_enr_id,
    'enrollmentEpoch', p_enr_epoch,
    'environmentId', p_env,
    'environmentKeySha256', repeat('a', 64),
    'endpoint', p_endpoint,
    'expectedEpoch', p_expected,
    'expiresAt', floor(extract(epoch from clock_timestamp()))::bigint + p_exp_offset_sec
  )
$$;

create function pg_temp.make_proof(
  p_company uuid, p_dev uuid, p_enr_id text, p_enr_epoch integer, p_env uuid,
  p_endpoint text, p_expected bigint, p_nonce text, p_exp_offset_sec integer default 60
) returns jsonb language sql as $$
  select jsonb_build_object(
    'operation', 'company_base_mac_set',
    'companyId', p_company,
    'deviceServiceId', p_dev,
    'enrollmentId', p_enr_id,
    'enrollmentEpoch', p_enr_epoch,
    'environmentId', p_env,
    'environmentKeySha256', repeat('a', 64),
    'expectedEpoch', p_expected,
    'endpoint', p_endpoint,
    'bodyDigest', repeat('b', 64),
    'nonce', p_nonce,
    'expiresAt', floor(extract(epoch from clock_timestamp()))::bigint + p_exp_offset_sec
  )
$$;

\set sealed_cred_1 'v1.AAAAAAAAAAAAAAAA.BBBBBBBBBBBBBBBBBBBBBB.CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC'
\set sealed_cred_2 'v1.DDDDDDDDDDDDDDDD.EEEEEEEEEEEEEEEEEEEEEE.FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF'

-- ── 3. App Review Freeze (0672 Hold Predicate) ───────────────────────────────────────────────
select is(
  atum.company_base_mac_status(:'owner_id', :'held_company')->>'error',
  'rollout_held',
  'held company c1c00001 fails closed on status'
);
select is(
  atum.company_base_mac_status(:'held_reviewer', :'comp_a')->>'error',
  'rollout_held',
  'held reviewer c1c00002 fails closed on status even on normal company'
);
select is(
  atum.company_base_mac_set(
    :'owner_id', :'held_company',
    pg_temp.make_set_input(:'mac_owner', 'enr-1', 2, :'env_owner', 'https://base1.atumplatform.com', 0),
    pg_temp.make_proof(:'held_company', :'mac_owner', 'enr-1', 2, :'env_owner', 'https://base1.atumplatform.com', 0, 'nonce_held_company_000001'),
    :'owner_key_id', :'sealed_cred_1', 1
  )->>'error',
  'rollout_held',
  'held company c1c00001 fails closed on set'
);
select is(
  atum.company_base_mac_set(
    :'held_reviewer', :'comp_a',
    pg_temp.make_set_input(:'mac_held', 'enr-h', 1, :'env_owner', 'https://baseh.atumplatform.com', 0),
    pg_temp.make_proof(:'comp_a', :'mac_held', 'enr-h', 1, :'env_owner', 'https://baseh.atumplatform.com', 0, 'nonce_held_actor_00000001'),
    :'held_key_id', :'sealed_cred_1', 1
  )->>'error',
  'rollout_held',
  'held reviewer c1c00002 fails closed on set'
);
select is(
  atum.company_base_mac_clear(:'owner_id', :'held_company')->>'error',
  'rollout_held',
  'held company c1c00001 fails closed on clear'
);
select is(
  atum.company_base_mac_grant_mint(:'held_company', :'agent_a', :'room_inc_a', 1, 'claude-sonnet-4', repeat('1', 64), repeat('2', 64))->>'error',
  'rollout_held',
  'held company fails closed on grant mint'
);

-- ── 4. Status, Authorization, Set Validation & Replay Protection ─────────────────────────────
select is(
  atum.company_base_mac_status(:'outsider_id', :'comp_a')->>'error',
  'authority_denied',
  'non-member cannot read status'
);
select is(
  atum.company_base_mac_status(:'owner_id', :'comp_a')#>>'{status,state}',
  'unset',
  'unset company reports state=unset'
);
select is(
  (atum.company_base_mac_status(:'owner_id', :'comp_a')#>>'{status,epoch}')::int,
  0,
  'unset company reports epoch=0'
);

-- Member cannot set
select is(
  atum.company_base_mac_set(
    :'member_id', :'comp_a',
    pg_temp.make_set_input(:'mac_owner', 'enr-1', 2, :'env_owner', 'https://base1.atumplatform.com', 0),
    pg_temp.make_proof(:'comp_a', :'mac_owner', 'enr-1', 2, :'env_owner', 'https://base1.atumplatform.com', 0, 'nonce_member_denied_00001'),
    :'owner_key_id', :'sealed_cred_1', 1
  )->>'error',
  'authority_denied',
  'regular member cannot set Base Mac'
);

-- Owner cannot set someone else's Mac
select is(
  atum.company_base_mac_set(
    :'owner_id', :'comp_a',
    pg_temp.make_set_input(:'mac_admin', 'enr-2', 3, :'env_admin', 'https://base2.atumplatform.com', 0),
    pg_temp.make_proof(:'comp_a', :'mac_admin', 'enr-2', 3, :'env_admin', 'https://base2.atumplatform.com', 0, 'nonce_other_mac_00000001'),
    :'admin_key_id', :'sealed_cred_1', 1
  )->>'error',
  'device_not_owned',
  'owner cannot bind another person Mac as Base Mac'
);

-- Owner cannot set revoked Mac
select is(
  atum.company_base_mac_set(
    :'owner_id', :'comp_a',
    pg_temp.make_set_input(:'mac_revoked', 'enr-r', 1, :'env_owner', 'https://baser.atumplatform.com', 0),
    pg_temp.make_proof(:'comp_a', :'mac_revoked', 'enr-r', 1, :'env_owner', 'https://baser.atumplatform.com', 0, 'nonce_revoked_mac_000001'),
    :'revoked_key_id', :'sealed_cred_1', 1
  )->>'error',
  'device_not_owned',
  'revoked Mac cannot be set as Base Mac'
);

-- Extra keys rejected
select is(
  atum.company_base_mac_set(
    :'owner_id', :'comp_a',
    pg_temp.make_set_input(:'mac_owner', 'enr-1', 2, :'env_owner', 'https://base1.atumplatform.com', 0) || '{"extra":1}'::jsonb,
    pg_temp.make_proof(:'comp_a', :'mac_owner', 'enr-1', 2, :'env_owner', 'https://base1.atumplatform.com', 0, 'nonce_extra_key_00000001'),
    :'owner_key_id', :'sealed_cred_1', 1
  )->>'error',
  'invalid',
  'extra keys in set input are rejected'
);

-- Bad verified key ID rejected
select is(
  atum.company_base_mac_set(
    :'owner_id', :'comp_a',
    pg_temp.make_set_input(:'mac_owner', 'enr-1', 2, :'env_owner', 'https://base1.atumplatform.com', 0),
    pg_temp.make_proof(:'comp_a', :'mac_owner', 'enr-1', 2, :'env_owner', 'https://base1.atumplatform.com', 0, 'nonce_bad_key_0000000001'),
    :'admin_key_id', :'sealed_cred_1', 1
  )->>'error',
  'bad_proof',
  'mismatched verified key ID fails closed'
);

-- Expired proof rejected
select is(
  atum.company_base_mac_set(
    :'owner_id', :'comp_a',
    pg_temp.make_set_input(:'mac_owner', 'enr-1', 2, :'env_owner', 'https://base1.atumplatform.com', 0),
    pg_temp.make_proof(:'comp_a', :'mac_owner', 'enr-1', 2, :'env_owner', 'https://base1.atumplatform.com', 0, 'nonce_expired_proof_0001', -10),
    :'owner_key_id', :'sealed_cred_1', 1
  )->>'error',
  'bad_proof',
  'expired proof fails closed'
);

-- Wrong expectedEpoch rejected
select is(
  atum.company_base_mac_set(
    :'owner_id', :'comp_a',
    pg_temp.make_set_input(:'mac_owner', 'enr-1', 2, :'env_owner', 'https://base1.atumplatform.com', 5),
    pg_temp.make_proof(:'comp_a', :'mac_owner', 'enr-1', 2, :'env_owner', 'https://base1.atumplatform.com', 5, 'nonce_wrong_epoch_000001'),
    :'owner_key_id', :'sealed_cred_1', 1
  )->>'error',
  'epoch_conflict',
  'stale expectedEpoch fails with epoch_conflict'
);

-- Valid owner set succeeds (epoch 0 -> 1)
select atum.company_base_mac_set(
  :'owner_id', :'comp_a',
  pg_temp.make_set_input(:'mac_owner', 'enr-1', 2, :'env_owner', 'https://base1.atumplatform.com', 0),
  pg_temp.make_proof(:'comp_a', :'mac_owner', 'enr-1', 2, :'env_owner', 'https://base1.atumplatform.com', 0, 'nonce_valid_set_00000001'),
  :'owner_key_id', :'sealed_cred_1', 1
) as set_res \gset

select is((:'set_res'::jsonb->>'ok')::boolean, true, 'valid owner set succeeds');
select is((:'set_res'::jsonb#>>'{status,epoch}')::int, 1, 'first set sets epoch=1');
select is(:'set_res'::jsonb#>>'{status,state}', 'active', 'first set sets state=active');
select is((:'set_res'::jsonb#>>'{status,ready}')::boolean, false, 'set alone does not establish authenticated Work readiness');
select ok(
  not (:'set_res'::text ~ 'v1\.AAAAAAAAAAAAAAAA|credentialRef|credential_ref'),
  'set response contains zero credential material'
);

-- Member can read metadata-only status with zero secrets
select atum.company_base_mac_status(:'member_id', :'comp_a') as member_status \gset
select is((:'member_status'::jsonb->>'ok')::boolean, true, 'member can read metadata-only status');
select is(:'member_status'::jsonb#>>'{status,state}', 'active', 'member sees active state');
select ok(
  not (:'member_status'::text ~ 'v1\.AAAAAAAAAAAAAAAA|credentialRef|credential_ref'),
  'status response contains zero credential material'
);

-- Replay of the exact nonce fails closed
select is(
  atum.company_base_mac_set(
    :'owner_id', :'comp_a',
    pg_temp.make_set_input(:'mac_owner', 'enr-1', 2, :'env_owner', 'https://base1.atumplatform.com', 1),
    pg_temp.make_proof(:'comp_a', :'mac_owner', 'enr-1', 2, :'env_owner', 'https://base1.atumplatform.com', 1, 'nonce_valid_set_00000001'),
    :'owner_key_id', :'sealed_cred_1', 1
  )->>'error',
  'proof_replayed',
  'replaying a previously used nonce returns proof_replayed'
);

-- Personal Work (0592) and Company Work (0646) completely untouched
select is(
  (select personal_floor_epoch from atum_private.work_routes where device_service_id = :'mac_owner'),
  null::integer,
  'setting Base Mac leaves personal work_routes.personal_floor_epoch untouched'
);
select is(
  (select count(*)::int from atum_private.work_phone_company_hosts where device_service_id = :'mac_owner'),
  0,
  'setting Base Mac does not register device in 0641/0646 work_phone_company_hosts'
);

-- ── 5. Turn Grants: Mint, Check, Scope Enforcement, One-Time Redeem, Replay, Stale Heartbeat ──
\set tok_dig_1 '1111111111111111111111111111111111111111111111111111111111111111'
\set tok_dig_2 '2222222222222222222222222222222222222222222222222222222222222222'
\set tok_dig_3 '3333333333333333333333333333333333333333333333333333333333333333'
\set inp_dig_1 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
\set inp_dig_2 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'

select is(atum.company_base_mac_grant_revoke(:'held_company')->>'error', 'rollout_held',
  'held company rejects explicit grant revocation');
select is(atum.company_base_mac_grant_mint(:'comp_a', :'agent_a', :'room_inc_a', 1,
  'claude-sonnet-4', :'inp_dig_1', :'tok_dig_1')->>'error', 'base_mac_stale_heartbeat',
  'set alone cannot mint a grant');
select atum.company_base_mac_heartbeat(:'owner_id', :'comp_a', :'mac_owner', 2, 1, :'owner_key_id');
select is(atum.company_base_mac_grant_mint(:'comp_a', :'agent_a', :'room_inc_a', 1,
  'claude-sonnet-4', :'inp_dig_1', :'tok_dig_1')->>'error', 'grant_scope_mismatch',
  'a caller-supplied room and digest without an admitted turn are not authority');

-- Exercise real S1 room, runtime, membership, funding and turn admission.
update atum_private.company_funding_policy set task_limit=1000, company_daily_limit_micro_protons=20000,
  requester_daily_limit_micro_protons=10000 where company=:'comp_a';
select ledger._topup(:'comp_a', 500000, 'base wallet', 'base-wallet', atum_private.company_ledger_accounts(:'comp_a'));
insert into atum_private.company_s2_policy(company, shared, retention, model_alias)
  values (:'comp_a', true, 'retain_in_place', 'nguyet-thuc');
insert into atum_private.company_s2_release(plugin_revision) values ('s3-plugin');
update atum_private.company_channel_rooms room set
  reconciled_members=atum_private.company_channel_expected_members(room.company,room.channel),
  reconciled_exclusions=atum_private.company_channel_expected_exclusions(room.company,room.channel)
where room.company=:'comp_a';
insert into atum_private.company_runtime_cutovers(
  agent,company,kind,executor,state,partition_channel,partition_room,inventory,retained_digest)
select a.agent,a.company,'company',a.executor,'serving',cr.channel,cr.room,'{}',repeat('a',64)
from atum_private.company_ai_agents a join atum_private.company_channel_rooms cr on cr.company=a.company
where a.agent=:'agent_a' and cr.channel=current_setting('d0.channel')::uuid;
select id as room_inc_a, room_id as room from atum_private.company_agent_rooms
where agent=:'agent_a' and kind='channel' and status='open' \gset
select atum.company_s2_health_report('d0-company-runtime', jsonb_build_object(
  'schemaVersion',2,'complete',true,'healthy',true,'pluginRevision','s3-plugin','imageLabel',true,
  'joinedRooms',jsonb_build_array(:'room'::text),'pendingInvites','[]'::jsonb,
  'containerStartedAt',clock_timestamp()-interval '1 minute'));
create function pg_temp.reserve_base(p_event text, p_digest text, p_work boolean default false) returns uuid language plpgsql as $$
declare v_room text; src jsonb;
begin
  select cr.room,jsonb_build_object('channelId',ch.id,'memberPrincipal',a.member,
    'admissionGeneration',a.generation,'channelGeneration',ch.generation,'threadRootEventId','$base',
    'readersProved',true,'originServerTs',(extract(epoch from clock_timestamp())*1000)::bigint)
  into strict v_room,src
  from atum_private.company_channels ch join atum_private.company_channel_admissions a on a.channel=ch.id
    join atum_private.company_channel_rooms cr on cr.channel=ch.id
  where ch.id=current_setting('d0.channel')::uuid and a.member=current_setting('d0.owner')::uuid;
  if p_work then
    perform atum.scoped_work_reserve('d0-company-runtime',v_room,p_event,src,jsonb_build_object('capabilityDigest',p_digest));
  else
    perform atum.company_turn('d0-company-runtime',v_room,p_event,src,'reserve',jsonb_build_object('capabilityDigest',p_digest));
  end if;
  return (select id from atum_private.company_turns where event=p_event and admitted);
end $$;
select pg_temp.reserve_base('$base1',repeat('a',64)) as turn_id \gset
select to_regprocedure('atum.scoped_work_route(text,text,text,text,uuid,text,text)') is not null as scoped_relay \gset
\if :scoped_relay
\ir fixtures/0681_scoped_work_relay.sql
\endif
select is(atum.company_base_mac_grant_mint(:'comp_a', :'agent_a', gen_random_uuid(), 1,
  'claude-sonnet-4', :'inp_dig_1', :'tok_dig_1', 60, :'turn_id')->>'error', 'grant_scope_mismatch',
  'an unrelated room cannot use a real admitted turn');

select atum.company_base_mac_grant_mint(
  :'comp_a', :'agent_a', :'room_inc_a', 1, 'claude-sonnet-4', :'inp_dig_1', :'tok_dig_1', 60, :'turn_id', 300
) as grant1 \gset

select is((:'grant1'::jsonb->>'ok')::boolean, true, 'grant mint succeeds on active Base Mac');
select is((:'grant1'::jsonb->>'epoch')::int, 1, 'minted grant binds current epoch');
select ok(
  not (:'grant1'::text ~ 'v1\.AAAAAAAAAAAAAAAA|credentialRef'),
  'grant mint response omits sealed credentialRef'
);

select is(
  (atum.company_base_mac_grant_check((:'grant1'::jsonb->>'grantId')::uuid, :'comp_a', 1)->>'active')::boolean,
  true,
  'grant check confirms active grant'
);

-- Scope mismatch on redeem fails without consuming grant
select is(
  atum.company_base_mac_grant_redeem(
    :'tok_dig_1', :'comp_a', :'agent_a', :'room_inc_a', 1, :'mac_owner', 1, 'claude-sonnet-4', :'inp_dig_2'
  )->>'error',
  'grant_scope_mismatch',
  'redeem with mismatched input_digest fails with grant_scope_mismatch'
);
select is(
  atum.company_base_mac_grant_redeem(
    :'tok_dig_1', :'comp_a', :'agent_a', :'room_inc_a', 8, :'mac_owner', 1, 'claude-sonnet-4', :'inp_dig_1'
  )->>'error',
  'grant_scope_mismatch',
  'redeem with mismatched process_generation fails with grant_scope_mismatch'
);

-- Exact scope redeem succeeds once and returns sealed credentialRef for trusted broker
select atum.company_base_mac_grant_redeem(
  :'tok_dig_1', :'comp_a', :'agent_a', :'room_inc_a', 1, :'mac_owner', 1, 'claude-sonnet-4', :'inp_dig_1'
) as redeem1 \gset

select is((:'redeem1'::jsonb->>'ok')::boolean, true, 'exact-scope grant redeem succeeds');
select is(:'redeem1'::jsonb->>'credentialRef', :'sealed_cred_1', 'redeem returns sealed credentialRef to service_role broker');
select is(
  atum.company_base_mac_grant_redeem(
    :'tok_dig_1', :'comp_a', :'agent_a', :'room_inc_a', 1, :'mac_owner', 1, 'claude-sonnet-4', :'inp_dig_1'
  )->>'error',
  'grant_replayed',
  'second redeem of same grant returns grant_replayed'
);

select is(atum.company_base_mac_grant_mint(:'comp_a', :'agent_a', :'room_inc_a', 1,
  'claude-sonnet-4', :'inp_dig_2', :'tok_dig_2', 60, :'turn_id')->>'error', 'grant_replayed',
  'changing the input cannot mint a second grant for the same turn');
select is(pg_temp.err($$select atum.company_turn_model_reserve(repeat('a',64),'wallet','nguyet-thuc',10)$$),
  'matrix_denied:base_mac_turn','wallet call cannot follow Base dispatch');
select atum_private.company_turn_begin_close(:'turn_id','done');
select is((atum_private.company_turn_finish(:'turn_id')).charged,0::bigint,'no wallet charge on Base turn');
update atum_private.company_turns set disposition='reply',window_expires_at=clock_timestamp()+interval '60 seconds'
  where id=:'turn_id';
select is(atum.company_base_mac_grant_check((:'grant1'::jsonb->>'grantId')::uuid, :'comp_a',1)->>'error',
  'grant_scope_mismatch','a settled turn loses execution authority');
select pg_temp.reserve_base('$base2',repeat('b',64)) as turn_id \gset

-- Stale heartbeat fails closed on mint and status reports ready=false
update atum_private.company_base_macs
  set last_heartbeat_at = clock_timestamp() - interval '10 minutes'
where company_id = :'comp_a';

select is(
  (atum.company_base_mac_status(:'owner_id', :'comp_a')#>>'{status,ready}')::boolean,
  false,
  'stale heartbeat reports ready=false'
);
select is(
  atum.company_base_mac_grant_mint(
    :'comp_a', :'agent_a', :'room_inc_a', 1, 'claude-sonnet-4', :'inp_dig_1', :'tok_dig_2', 60, :'turn_id', 300
  )->>'error',
  'base_mac_stale_heartbeat',
  'stale heartbeat refuses grant mint'
);

-- Heartbeat RPC restores readiness
select is(
  (atum.company_base_mac_heartbeat(:'owner_id', :'comp_a', :'mac_owner', 2, 1, :'owner_key_id')#>>'{status,ready}')::boolean,
  not :'scoped_relay'::boolean,
  'heartbeat confirms liveness but only a consented Work publication can now be ready'
);

-- Mint grant 2 (stays issued) + test explicit revoke on grant 3
select atum.company_base_mac_grant_mint(
  :'comp_a', :'agent_a', :'room_inc_a', 1, 'claude-sonnet-4', :'inp_dig_1', :'tok_dig_2', 60, :'turn_id', 300
) as grant2 \gset
select is((:'grant2'::jsonb->>'ok')::boolean, true, 'second grant minted after heartbeat refresh');

select atum_private.company_turn_begin_close(:'turn_id','done');
select pg_temp.reserve_base('$base3',repeat('d',64)) as turn_id \gset
select atum.company_base_mac_grant_mint(
  :'comp_a', :'agent_a', :'room_inc_a', 1, 'claude-sonnet-4', :'inp_dig_1', :'tok_dig_3', 60, :'turn_id', 300
) as grant3 \gset
select is(
  (atum.company_base_mac_grant_revoke(:'comp_a', (:'grant3'::jsonb->>'grantId')::uuid, 'operator_cancel')->>'revokedCount')::int,
  1,
  'explicit grant_revoke revokes target issued grant'
);
select is(
  atum.company_base_mac_grant_redeem(
    :'tok_dig_3', :'comp_a', :'agent_a', :'room_inc_a', 1, :'mac_owner', 1, 'claude-sonnet-4', :'inp_dig_1'
  )->>'error',
  'grant_revoked',
  'revoked grant cannot be redeemed'
);

-- ── 6. Replace & Offline Clear: Epoch Bump, Tombstone, Grant Revocation, Turn Cancellation ───
-- Insert a synthetic pending base-mac company_turn row to prove revocation cancels it!
insert into atum_private.company_turns(
  company, agent, room, event, audience, member, proof, generation, computer, incarnation,
  context_epoch, capability_digest, reserve_state, admitted, state, disposition, notice_kind, window_expires_at
) values (
  :'comp_a', :'agent_a', '!room0676:atumplatform.com', '$evt0676_base_1', 'company', :'owner_id',
  jsonb_build_object('route', 'company_base_mac', 'baseMacEpoch', 1), 7,
  '06760000-0000-4000-8000-00000000f001', '06760000-0000-4000-8000-00000000f002',
  1, repeat('c', 64), 'policy_refused', false, null, 'notice', 'unavailable', clock_timestamp() + interval '5 minutes'
);

-- Admin replaces Owner's Mac (epoch 1 -> 2)
select atum.company_base_mac_set(
  :'admin_id', :'comp_a',
  pg_temp.make_set_input(:'mac_admin', 'enr-2', 3, :'env_admin', 'https://base2.atumplatform.com', 1),
  pg_temp.make_proof(:'comp_a', :'mac_admin', 'enr-2', 3, :'env_admin', 'https://base2.atumplatform.com', 1, 'nonce_replace_admin_00001'),
  :'admin_key_id', :'sealed_cred_2', 1
) as replace_res \gset

select is((:'replace_res'::jsonb->>'ok')::boolean, true, 'admin replaces Base Mac atomically');
select is((:'replace_res'::jsonb#>>'{status,epoch}')::int, 2, 'replace bumps epoch 1 -> 2');
select is(
  (select reason from atum_private.company_base_mac_tombstones where company_id = :'comp_a' and epoch = 1),
  'replaced',
  'replace tombstones epoch 1 with reason=replaced'
);
select is(
  (select state from atum_private.company_base_mac_grants where token_digest = :'tok_dig_2'),
  'revoked',
  'replace revokes issued grants from epoch 1'
);
select ok(
  (select cancel_requested_at is not null from atum_private.company_base_mac_grants where token_digest = :'tok_dig_1'),
  'replace flags in-flight redeemed grant from epoch 1 for cancellation'
);
select is(
  (select disposition from atum_private.company_turns where event = '$evt0676_base_1'),
  'cancelled',
  'replace cancels pending base-mac company_turns'
);

select is((select count(*)::int from atum_private.company_turns where event in ('$base1','$base2','$base3')
  and disposition='cancelled' and window_expires_at is null),3,
  'replace cancels linked settled publication window, closing and open turns');
-- Member cannot clear
select is(
  atum.company_base_mac_clear(:'member_id', :'comp_a')->>'error',
  'authority_denied',
  'regular member cannot clear Base Mac'
);

-- Manual clear works even with offline Mac (epoch 2 -> 3)
select atum.company_base_mac_clear(:'owner_id', :'comp_a', 2) as clear_res \gset
select is((:'clear_res'::jsonb->>'ok')::boolean, true, 'owner clears Base Mac while Mac is offline');
select is((:'clear_res'::jsonb#>>'{status,state}'), 'cleared', 'clear sets state=cleared');
select is((:'clear_res'::jsonb#>>'{status,epoch}')::int, 3, 'clear atomically bumps epoch 2 -> 3');
select is(
  (select credential_ref from atum_private.company_base_macs where company_id = :'comp_a'),
  null::text,
  'clear wipes credential_ref to NULL'
);
select is(
  (select reason from atum_private.company_base_mac_tombstones where company_id = :'comp_a' and epoch = 2),
  'manual_clear',
  'clear writes tombstone for epoch 2'
);
select is(
  (atum.company_base_mac_clear(:'owner_id', :'comp_a')->>'alreadyCleared')::boolean,
  true,
  'repeat clear is idempotent with alreadyCleared=true'
);

-- ── 7. Automatic Same-Transaction Revocation Triggers ────────────────────────────────────────
-- 7a. Custodian role loss (admin demoted to member)
select atum.company_base_mac_set(
  :'admin_id', :'comp_a',
  pg_temp.make_set_input(:'mac_admin', 'enr-3', 3, :'env_admin', 'https://base2.atumplatform.com', 3),
  pg_temp.make_proof(:'comp_a', :'mac_admin', 'enr-3', 3, :'env_admin', 'https://base2.atumplatform.com', 3, 'nonce_trigger_role_000001'),
  :'admin_key_id', :'sealed_cred_2', 1
) as set_t1 \gset
select is((:'set_t1'::jsonb#>>'{status,epoch}')::int, 4, 're-set after clear advances epoch to 4');

update atum_private.company_memberships set role = 'member'
where company = :'comp_a' and member = :'admin_id';

select is(
  (select state || ':' || clear_reason || ':' || epoch::text from atum_private.company_base_macs where company_id = :'comp_a'),
  'cleared:custodian_role_lost:5',
  'demoting custodian admin to member auto-revokes and bumps epoch 4 -> 5'
);

-- Restore admin role and test membership departure
update atum_private.company_memberships set role = 'admin'
where company = :'comp_a' and member = :'admin_id';
select is(
  (atum.company_base_mac_set(
    :'admin_id', :'comp_a',
    pg_temp.make_set_input(:'mac_admin', 'enr-4', 3, :'env_admin', 'https://base2.atumplatform.com', 5),
    pg_temp.make_proof(:'comp_a', :'mac_admin', 'enr-4', 3, :'env_admin', 'https://base2.atumplatform.com', 5, 'nonce_trigger_depart_0001'),
    :'admin_key_id', :'sealed_cred_2', 1
  )#>>'{status,epoch}')::int,
  6,
  'set succeeds at epoch 6 before departure test'
);

update atum_private.company_memberships set state = 'removed'
where company = :'comp_a' and member = :'admin_id';

select is(
  (select state || ':' || clear_reason || ':' || epoch::text from atum_private.company_base_macs where company_id = :'comp_a'),
  'cleared:custodian_departed:7',
  'custodian membership departure auto-revokes and bumps epoch 6 -> 7'
);

-- 7b. Device rotation & revocation
select is(
  (atum.company_base_mac_set(
    :'owner_id', :'comp_a',
    pg_temp.make_set_input(:'mac_owner', 'enr-5', 2, :'env_owner', 'https://base1.atumplatform.com', 7),
    pg_temp.make_proof(:'comp_a', :'mac_owner', 'enr-5', 2, :'env_owner', 'https://base1.atumplatform.com', 7, 'nonce_trigger_rot_0000001'),
    :'owner_key_id', :'sealed_cred_1', 1
  )#>>'{status,epoch}')::int,
  8,
  'set succeeds at epoch 8 before device rotation test'
);

savepoint reassignment;
update atum_private.device_services set owner_principal=:'outsider_id' where device_service_id=:'mac_owner';
select is((select clear_reason from atum_private.company_base_macs where company_id=:'comp_a'),
  'device_reassigned','a change of device owner revokes the binding');
rollback to savepoint reassignment;
update atum_private.device_services set enrollment_epoch = 3 where device_service_id = :'mac_owner';

select is(
  (select state || ':' || clear_reason || ':' || epoch::text from atum_private.company_base_macs where company_id = :'comp_a'),
  'cleared:device_rotated:9',
  'device enrollment_epoch rotation auto-revokes and bumps epoch 8 -> 9'
);

-- Set again with new enrollment_epoch=3, then revoke device
select is(
  (atum.company_base_mac_set(
    :'owner_id', :'comp_a',
    pg_temp.make_set_input(:'mac_owner', 'enr-6', 3, :'env_owner', 'https://base1.atumplatform.com', 9),
    pg_temp.make_proof(:'comp_a', :'mac_owner', 'enr-6', 3, :'env_owner', 'https://base1.atumplatform.com', 9, 'nonce_trigger_devrev_0001'),
    :'owner_key_id', :'sealed_cred_1', 1
  )#>>'{status,epoch}')::int,
  10,
  'set succeeds at epoch 10 before device revocation test'
);

update atum_private.device_services set state = 'revoked', revoked_at = clock_timestamp()
where device_service_id = :'mac_owner';

select is(
  (select state || ':' || clear_reason || ':' || epoch::text from atum_private.company_base_macs where company_id = :'comp_a'),
  'cleared:device_revoked:11',
  'device revocation auto-revokes and bumps epoch 10 -> 11'
);

-- 7c. Company retirement & Custodian principal deletion on comp_b
update atum_private.device_services set state = 'active', revoked_at = null where device_service_id = :'mac_owner';
select is(
  (atum.company_base_mac_set(
    :'owner_id', :'comp_b',
    pg_temp.make_set_input(:'mac_owner', 'enr-b1', 3, :'env_owner', 'https://base1.atumplatform.com', 0),
    pg_temp.make_proof(:'comp_b', :'mac_owner', 'enr-b1', 3, :'env_owner', 'https://base1.atumplatform.com', 0, 'nonce_trigger_retire_0001'),
    :'owner_key_id', :'sealed_cred_1', 1
  )#>>'{status,epoch}')::int,
  1,
  'set succeeds on comp_b at epoch 1 before retirement test'
);

update atum_private.company_workspaces set retired_at = clock_timestamp() where principal = :'comp_b';

select is(
  (select state || ':' || clear_reason || ':' || epoch::text from atum_private.company_base_macs where company_id = :'comp_b'),
  'cleared:company_retired:2',
  'company retirement auto-revokes and bumps epoch 1 -> 2'
);

-- 7d. Custodian principal deletion (with real account_deletion_requests row per 0573 guard)
select is(
  (atum.company_base_mac_set(
    :'owner_id', :'comp_a',
    pg_temp.make_set_input(:'mac_owner', 'enr-7', 3, :'env_owner', 'https://base1.atumplatform.com', 11),
    pg_temp.make_proof(:'comp_a', :'mac_owner', 'enr-7', 3, :'env_owner', 'https://base1.atumplatform.com', 11, 'nonce_trigger_pdel_000001'),
    :'owner_key_id', :'sealed_cred_1', 1
  )#>>'{status,epoch}')::int,
  12,
  'set succeeds at epoch 12 before principal deletion test'
);

insert into atum_private.account_deletion_requests(
  principal, idempotency_key, body_digest, recovery_bearer_hash,
  status_token_hash, mas_subject, completes_by, apple_code_presented
) values (
  :'owner_id', 'base-mac-0676', repeat('a', 64), repeat('b', 64),
  repeat('c', 64), 'BaseMacOwner0676', clock_timestamp() + interval '1 day', false
);
update atum.principals set state = 'deleting' where id = :'owner_id';

select is(
  (select state || ':' || clear_reason || ':' || epoch::text from atum_private.company_base_macs where company_id = :'comp_a'),
  'cleared:custodian_deleted:13',
  'custodian principal deletion auto-revokes and bumps epoch 12 -> 13'
);

-- ── 8. Rollback Guard & Re-Apply (when invoked via run-model-policy-pgtap.sh) ────────────────
\if :{?base_down}
  -- Drain cancelled turns and simulate expiry of outstanding leases before the nonce guard.
  select atum_private.company_turn_finish(turn_id) from atum_private.company_base_mac_grants;
  update atum_private.company_base_mac_grants set issued_at=clock_timestamp()-interval '2 minutes',
    expires_at=clock_timestamp()-interval '1 minute' where state='redeemed';
  savepoint sp_rb_nonce;
  \set ON_ERROR_STOP off
  \i :base_down
  \set ON_ERROR_STOP on
  \if :ERROR
    rollback to savepoint sp_rb_nonce;
  \else
    rollback to savepoint sp_rb_nonce;
    select fail('rollback accepted live possession proofs');
  \endif
  select ok(
    to_regclass('atum_private.company_base_macs') is not null,
    'rollback refuses while unexpired nonces remain'
  );

  -- Clear nonces (simulate TTL expiry) and run clean rollback + re-apply.
  delete from atum_private.company_base_mac_nonces;
  \i :base_down
  select ok(
    to_regclass('atum_private.company_base_macs') is null
      and to_regclass('atum_private.company_base_mac_tombstones') is null
      and to_regclass('atum_private.company_base_mac_nonces') is null
      and to_regclass('atum_private.company_base_mac_grants') is null
      and to_regprocedure('atum.company_base_mac_status(uuid,uuid,integer)') is null,
    'clean rollback removes all 0676 tables and functions'
  );

  \i :base_up
  select ok(
    to_regclass('atum_private.company_base_macs') is not null
      and to_regprocedure('atum.company_base_mac_set(uuid,uuid,jsonb,jsonb,text,text,integer)') is not null
      and has_function_privilege('service_role', 'atum.company_base_mac_status(uuid,uuid,integer)', 'EXECUTE')
      and not has_function_privilege('authenticated', 'atum.company_base_mac_status(uuid,uuid,integer)', 'EXECUTE'),
    're-apply restores all 0676 tables, functions, and strict privileges'
  );
\endif

select * from finish();
rollback;
