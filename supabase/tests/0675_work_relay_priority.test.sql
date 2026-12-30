-- 0675: the owner's saved Mac order, and proven, revocable Mac peers.
-- Run through scripts/run-model-policy-pgtap.sh, which passes the stripped rollback (mac_down) and migration (mac_up).
-- Two-connection races cannot run in one transaction; docs/session-logs/2026-12-22-multimac-p1-sql-0674.md has them.
\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(320);

-- ── 1. Tables, functions and privileges ──────────────────────────────────────────────────────────────────────
select columns_are('atum_private', 'work_relay_priority', array['owner_principal', 'device_order', 'revision', 'updated_at']);
select columns_are('atum_private', 'work_desktop_peer_nonces', array['device_service_id', 'nonce', 'expires_at']);
select columns_are('atum_private', 'work_desktop_peer_bindings', array['assertion_id', 'owner_principal', 'caller_kind',
  'caller_id', 'caller_epoch', 'target_id', 'target_enrollment_epoch', 'route_epoch', 'environment_id', 'mobile_session',
  'created_at', 'expires_at']);
select ok((select relrowsecurity from pg_class where oid = t::regclass)
  and not exists (select from pg_policy where polrelid = t::regclass), t || ' has RLS on and no policy')
from unnest(array['atum_private.work_relay_priority', 'atum_private.work_desktop_peer_nonces',
  'atum_private.work_desktop_peer_bindings']) t;
select ok(not has_table_privilege(r, t, 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
  and not has_any_column_privilege(r, t, 'SELECT,INSERT,UPDATE,REFERENCES'), r || ' has no privilege on ' || t)
from unnest(array['public', 'anon', 'authenticated', 'ledger_service', 'atum_drive_ingress', 'service_role']) r,
  unnest(array['atum_private.work_relay_priority', 'atum_private.work_desktop_peer_nonces',
    'atum_private.work_desktop_peer_bindings']) t;

create temp table rpc(signature text, private boolean);
insert into rpc values
  ('atum.work_relay_priority_read(uuid)', false), ('atum.work_relay_priority_set(uuid,jsonb)', false),
  ('atum.work_desktop_peer_signed(uuid,jsonb,jsonb,text,uuid)', false),
  ('atum.work_mobile_sync_mint(uuid,uuid,uuid,uuid,jsonb)', false),
  ('atum.work_desktop_peer_check(uuid,uuid,jsonb,text)', false),
  ('atum_private.work_relay_priority_order_ok(uuid[])', true), ('atum_private.work_multimac_authority_ended()', true),
  ('atum_private.work_multimac_owner_deleted()', true), ('atum_private.work_multimac_company_host(uuid)', true),
  ('atum_private.work_desktop_peer_bind(uuid,uuid,text,uuid,integer,jsonb,jsonb)', true);
select ok((select prosecdef and proconfig = array['search_path=pg_catalog, pg_temp']
  and proowner = (select relowner from pg_class where oid = 'atum_private.work_routes'::regclass)
  from pg_proc where oid = signature::regprocedure), signature || ' is a definer with a pinned path and the trusted owner')
from rpc order by signature;
select ok(not has_function_privilege(r, signature, 'EXECUTE'), r || ' cannot execute ' || signature)
from rpc, unnest(array['public', 'anon', 'authenticated', 'ledger_service', 'atum_drive_ingress']) r order by signature, r;
select is(has_function_privilege('service_role', signature, 'EXECUTE'), not private,
  'service_role execute on ' || signature || ' is ' || not private) from rpc order by signature;
select ok(not exists (select from pg_proc p join rpc on p.oid = rpc.signature::regprocedure where p.prosrc ~* 'digest\s*\('),
  'no 0675 function hashes anything (0028)');

-- ── 2. Fixtures ──────────────────────────────────────────────────────────────────────────────────────────────
create function pg_temp.mac(n integer) returns uuid language sql immutable as
  $$ select ('06750000-0000-4000-8000-' || lpad(n::text, 12, '0'))::uuid $$;
create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare s text; m text; d text;
begin
  execute p_sql;
  return 'no error';
exception when others then
  get stacked diagnostics s = returned_sqlstate, m = message_text, d = pg_exception_detail;
  return s || '|' || m || '|' || d;
end $$;
create function pg_temp.set_order(p_owner uuid, p_revision bigint, variadic p_macs integer[]) returns jsonb language sql as $$
  select atum.work_relay_priority_set(p_owner, jsonb_build_object('expectedRevision', p_revision, 'deviceOrder',
    coalesce((select jsonb_agg(pg_temp.mac(n) order by o) from unnest(p_macs) with ordinality t(n, o)), '[]'::jsonb))) $$;
create function pg_temp.answer(p_revision bigint, variadic p_macs integer[]) returns jsonb language sql as $$
  select jsonb_build_object('revision', p_revision, 'deviceOrder',
    coalesce((select jsonb_agg(pg_temp.mac(n) order by o) from unnest(p_macs) with ordinality t(n, o)), '[]'::jsonb)) $$;
create function pg_temp.relay(p_owner uuid) returns text language sql as $$
  select string_agg(right(device_service_id::text, 2)::integer::text, ',' order by ord) from atum_private.work_mac_order(p_owner) $$;

select atum.matrix_resolve_principal('https://auth.atumplatform.com/', 'MultiMacOwnerA0675')->>'principal' as owner,
       atum.matrix_resolve_principal('https://auth.atumplatform.com/', 'MultiMacOwnerB0675')->>'principal' as other \gset
\set company '06750000-0000-4000-8000-0000000000c0'
\set suspended '06750000-0000-4000-8000-0000000000c1'
\set held 'c1c00002-0000-4000-8000-000000000001'
insert into atum.principals(id, kind, state) values (:'company', 'organization', 'active'), (:'suspended', 'human', 'suspended');
insert into atum.principals(id, kind, state) values (:'held', 'human', 'active') on conflict (id) do update set state = 'active';

-- 1-17 active with Work. 21 revoked, 22 never opened Work, 23 company host, 24 owes a new acceptance (0646),
-- 25 has a route of an old enrollment, 26 is not a Mac, 27 its Work has no address, 31-32 another owner, 41 held reviewer.
alter table atum_private.device_services drop constraint device_services_platform_check;
with macs as (
  select n, extensions.gen_random_bytes(91) as identity, extensions.gen_random_bytes(91) as approval
  from unnest(array[1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,21,22,23,24,25,26,27,31,32,41]) n
)
insert into atum_private.device_services(
  device_service_id, owner_principal, display_name, platform, os_version, identity_key_spki, identity_key_id, approval_key_spki,
  approval_key_id, matrix_user_id, matrix_device_id, matrix_fingerprint, enrollment_epoch, scopes, pinned_controller_keys,
  state, revoked_at, revoke_seq, created_at)
select pg_temp.mac(n), case when n in (31, 32) then :'other'::uuid when n = 41 then :'held'::uuid else :'owner'::uuid end,
  case when n = 6 then 'MacBook ' else 'Mac ' end || n, case when n = 26 then 'linux' else 'macos' end, '15.3', identity, atum_private.key_id(identity),
  approval, atum_private.key_id(approval), '@mac0675:atumplatform.com', 'MM0675' || n, repeat('C', 43), 2,
  array['terminal'], array[repeat('K', 43)], case when n = 21 then 'revoked' else 'active' end,
  case when n = 21 then clock_timestamp() end, case when n = 21 then 1 else 0 end, '2026-12-01'::timestamptz + n * interval '1 minute'
from macs;
insert into atum_private.work_routes(device_service_id, enrollment_epoch, route_epoch, socket_path,
  grant_accepted_ms, grant_epoch, personal_floor_epoch, personal_floor_at)
select device_service_id, case when device_service_id = pg_temp.mac(25) then 1 else 2 end, 3,
  case when device_service_id <> pg_temp.mac(27) then '/Users/nm/.atum/w/' || right(device_service_id::text, 12) || '/g' end,
  case when device_service_id = pg_temp.mac(24) then 1 end, case when device_service_id = pg_temp.mac(24) then 1 end,
  case when device_service_id = pg_temp.mac(24) then 2 end, case when device_service_id = pg_temp.mac(24) then now() end
from atum_private.device_services
where device_service_id::text like '06750000-%' and device_service_id not in (pg_temp.mac(21), pg_temp.mac(22));
insert into atum_private.work_device_liveness(device_service_id, enrollment_epoch, route_epoch, tunnel_state, last_heartbeat_at)
select pg_temp.mac(n), 2, 3, s, clock_timestamp() - a from (values
  (1, 'online', interval '0'), (2, 'online', interval '0'), (3, 'degraded', interval '2 minutes'),
  (4, 'sleeping', interval '20 minutes'), (5, 'online', interval '10 minutes'), (23, 'online', interval '0'),
  (31, 'online', interval '0'), (41, 'online', interval '0')) t(n, s, a);
insert into atum_private.work_phone_company_hosts(device_service_id, company_principal) values (pg_temp.mac(23), :'company');

select pg_temp.relay(:'owner') as base_order, atum_private.work_snapshot_revision(:'owner') as base_revision,
  atum_private.work_snapshot_revision(:'other') as other_revision \gset

-- ── 3. The saved order ───────────────────────────────────────────────────────────────────────────────────────
set local role anon;
select throws_ok(format('select atum.work_relay_priority_read(%L)', :'owner'), '42501', null, 'anon cannot read');
select throws_ok(format('select atum.work_relay_priority_set(%L, %L)', :'owner', '{}'), '42501', null, 'anon cannot save');
reset role;
set local role authenticated;
select throws_ok(format('select atum.work_relay_priority_read(%L)', :'owner'), '42501', null, 'authenticated cannot read');
select throws_ok(format('select atum.work_relay_priority_set(%L, %L)', :'owner', '{}'), '42501', null, 'authenticated cannot save');
reset role;
set local role service_role;
select is(atum.work_relay_priority_read(:'owner'), '{"revision": 0, "deviceOrder": []}'::jsonb, 'no row reads as revision 0');
select is(atum.work_relay_priority_set(:'owner', '{"expectedRevision": 0, "deviceOrder": []}'),
  '{"revision": 0, "deviceOrder": []}'::jsonb, 'saving nothing over nothing changes nothing');
select throws_ok('select 1 from atum_private.work_relay_priority', '42501', null, 'service_role cannot read the table');
reset role;
select is((select count(*) from atum_private.work_relay_priority where owner_principal = :'owner'), 0::bigint, 'and makes no row');

select is(pg_temp.err(format('select atum.work_relay_priority_set(%L, %L::jsonb)', :'owner', v)),
  'P0001|matrix_invalid|invalid', 'refuses ' || what)
from (values
  ('SQL null', null), ('null', 'null'), ('an array', '[]'), ('an empty object', '{}'),
  ('no revision', '{"deviceOrder": []}'), ('no order', '{"expectedRevision": 0}'),
  ('a text revision', '{"expectedRevision": "0", "deviceOrder": []}'),
  ('a negative revision', '{"expectedRevision": -1, "deviceOrder": []}'),
  ('a fraction', '{"expectedRevision": 0.5, "deviceOrder": []}'),
  ('an unsafe revision', '{"expectedRevision": 9007199254740992, "deviceOrder": []}'),
  ('a huge revision', '{"expectedRevision": 1e30, "deviceOrder": []}'),
  ('an extra key', '{"expectedRevision": 0, "deviceOrder": [], "note": 1}'),
  ('a forged owner', '{"expectedRevision": 0, "deviceOrder": [], "ownerPrincipal": "06750000-0000-4000-8000-000000000031"}'),
  ('a forged revision', '{"expectedRevision": 0, "deviceOrder": [], "revision": 9}'),
  ('a null order', '{"expectedRevision": 0, "deviceOrder": null}'),
  ('an object order', '{"expectedRevision": 0, "deviceOrder": {}}'),
  ('a null entry', '{"expectedRevision": 0, "deviceOrder": [null]}'),
  ('a number entry', '{"expectedRevision": 0, "deviceOrder": [1]}'),
  ('a nested entry', '{"expectedRevision": 0, "deviceOrder": [["06750000-0000-4000-8000-000000000001"]]}'),
  ('a bad ID', '{"expectedRevision": 0, "deviceOrder": ["mac-1"]}'),
  ('a duplicate', '{"expectedRevision": 0, "deviceOrder": ["06750000-0000-4000-8000-000000000001", "06750000-0000-4000-8000-000000000001"]}')
) t(what, v);
select is(pg_temp.err(format('select pg_temp.set_order(%L, 0, variadic array(select generate_series(1, 17)))', :'owner')),
  'P0001|matrix_invalid|invalid', 'refuses 17 Macs');

select is(pg_temp.err(format('select pg_temp.set_order(%L, 0, 1, %s)', :'owner', n)), 'P0001|matrix_denied|', 'denies ' || what)
from (values (31, 'another owner''s Mac'), (99, 'an unknown Mac, in the same words'), (21, 'a revoked Mac'),
  (22, 'a Mac that never opened Work'), (23, 'a company host'), (24, 'a Mac that owes a new acceptance'),
  (25, 'a Mac whose Work belongs to an old enrollment'), (26, 'a device that is not a Mac'), (27, 'a Mac without a Work address')) t(n, what);
select is(pg_temp.err(format('select atum.work_relay_priority_read(%L)', p)), 'P0001|matrix_denied|', 'read denies ' || what)
from (values (:'company', 'an organization'), (:'suspended', 'a suspended owner'), (:'held', 'the held App Review principal'),
  (gen_random_uuid()::text, 'an unknown owner'), (null, 'no owner')) t(p, what);
select is(pg_temp.err(format('select atum.work_relay_priority_set(%L, %L)', p, '{"expectedRevision": 0, "deviceOrder": []}')),
  'P0001|matrix_denied|', 'set denies ' || what)
from (values (:'company', 'an organization'), (:'suspended', 'a suspended owner'), (:'held', 'the held App Review principal'),
  (gen_random_uuid()::text, 'an unknown owner')) t(p, what);
select is(pg_temp.err(format('select pg_temp.set_order(%L, 0, 41)', :'held')), 'P0001|matrix_denied|',
  'the held principal cannot rank its own Mac');
select is(pg_temp.err(format('select pg_temp.set_order(%L, 5, 1)', :'owner')), 'PT409|matrix_conflict|selection_revision',
  'a stale first save conflicts');
select is((select count(*) from atum_private.work_relay_priority), 0::bigint, 'no refused save left a row');
select is(pg_temp.relay(:'owner'), :'base_order', 'no row: the order is still 0668''s');

set local role service_role;
select is(pg_temp.set_order(:'owner', 0, 3, 2), pg_temp.answer(1, 3, 2), 'a partial order saves at revision 1');
select is(atum.work_relay_priority_read(:'owner'), pg_temp.answer(1, 3, 2), 'and reads back');
reset role;
select is(split_part(pg_temp.relay(:'owner'), ',', 1) || ',' || split_part(pg_temp.relay(:'owner'), ',', 2), '3,2',
  'ranked Macs come first, a degraded one included');
select is((select string_agg(x, ',' order by o) from unnest(string_to_array(pg_temp.relay(:'owner'), ',')) with ordinality t(x, o)
    where x not in ('2', '3')),
  (select string_agg(x, ',' order by o) from unnest(string_to_array(:'base_order', ',')) with ordinality t(x, o)
    where x not in ('2', '3')), 'unranked Macs keep 0668''s order behind them');
select is(atum_private.work_snapshot_revision(:'owner'), :base_revision + 1, 'saving moves the snapshot revision');
select is(atum_private.work_snapshot_revision(:'other'), :other_revision, 'and only this owner''s');
select is(pg_temp.set_order(:'owner', 1, 3, 2), pg_temp.answer(1, 3, 2), 'the same order keeps its revision');
select is(pg_temp.err(format('select pg_temp.set_order(%L, 0, 3, 2)', :'owner')), 'PT409|matrix_conflict|selection_revision',
  'a stale revision conflicts even with the same order');
select is(pg_temp.err(format('select pg_temp.set_order(%L, 2, 3, 2)', :'owner')), 'PT409|matrix_conflict|selection_revision',
  'a future revision conflicts');
select is(pg_temp.err(format('select pg_temp.set_order(%L, 0, 31)', :'owner')), 'PT409|matrix_conflict|selection_revision',
  'the revision is checked before the Macs');
select is(pg_temp.set_order(:'owner', 1, 4, 5, 2), pg_temp.answer(2, 4, 5, 2), 'a sleeping and an offline Mac may be ranked');
select ok(position(',4,5' in pg_temp.relay(:'owner')) > 0 and split_part(pg_temp.relay(:'owner'), ',', 1) = '2',
  'but stay behind every Mac that could answer, in the saved order');
select is(pg_temp.set_order(:'owner', 2, variadic array(select generate_series(16, 1, -1))),
  pg_temp.answer(3, variadic array(select generate_series(16, 1, -1))), 'sixteen Macs save');
select is(pg_temp.relay(:'other'), '31,32', 'another owner''s order is untouched');
select is(atum.work_relay_priority_read(:'other'), '{"revision": 0, "deviceOrder": []}'::jsonb, 'and reads nothing of it');
select is(pg_temp.set_order(:'owner', 3, variadic '{}'), pg_temp.answer(4, variadic '{}'), 'an empty order saves');
select is(atum.work_relay_priority_read(:'owner'), pg_temp.answer(4, variadic '{}'), 'and keeps its revision');
select is(pg_temp.relay(:'owner'), :'base_order', 'an empty order ranks like no order');
select throws_ok(format('update atum_private.work_relay_priority set %s where owner_principal = %L', v, :'owner'), '23514', null,
  'the table refuses ' || v)
from unnest(array['revision = 0', 'revision = 9007199254740992', 'device_order = array[null]::uuid[]',
  'device_order = array[owner_principal, owner_principal]',
  'device_order = array(select gen_random_uuid() from generate_series(1, 17))']) v;

-- Names a caller could shadow never reach the functions.
create schema evil0675;
create function evil0675.cardinality(uuid[]) returns integer language sql as 'select 0';
create function evil0675.clock_timestamp() returns timestamptz language sql as $$ select '2000-01-01'::timestamptz $$;
create temp table principals(id uuid, kind text, state text);
create temp table work_relay_priority(owner_principal uuid, device_order uuid[], revision bigint);
set local search_path = pg_temp, evil0675, pg_catalog;
select atum.work_relay_priority_set(:'owner', jsonb_build_object('expectedRevision', 4, 'deviceOrder', jsonb_build_array(pg_temp.mac(1), pg_temp.mac(2)))) as shadow \gset
set local search_path = public, extensions;
select is(:'shadow'::jsonb, pg_temp.answer(5, 1, 2), 'a shadowing search_path changes nothing');
select is((select count(*) from pg_temp.work_relay_priority), 0::bigint, 'and the shadow table stays empty');
select ok((select updated_at > now() - interval '1 day' from atum_private.work_relay_priority where owner_principal = :'owner'),
  'the time is the server''s');

-- ── 4. What ends a rank ──────────────────────────────────────────────────────────────────────────────────────
select is(pg_temp.set_order(:'owner', 5, 11, 12, 13, 14, 15, 1), pg_temp.answer(6, 11, 12, 13, 14, 15, 1), 'six ranked Macs');
update atum_private.device_services set state = 'revoked', revoked_at = clock_timestamp(), revoke_seq = revoke_seq + 1
  where device_service_id = pg_temp.mac(11);
select is(atum.work_relay_priority_read(:'owner'), pg_temp.answer(7, 12, 13, 14, 15, 1), 'revoking a Mac removes it and moves the revision');
select is(pg_temp.err(format('select pg_temp.set_order(%L, 6, 11, 12)', :'owner')), 'PT409|matrix_conflict|selection_revision',
  'a save made before the revoke conflicts');
select is(pg_temp.err(format('select pg_temp.set_order(%L, 7, 11, 12)', :'owner')), 'P0001|matrix_denied|', 'and the revoked Mac cannot return');
update atum_private.device_services set enrollment_epoch = 3, rotated_at = clock_timestamp() where device_service_id = pg_temp.mac(12);
select is(atum.work_relay_priority_read(:'owner'), pg_temp.answer(8, 13, 14, 15, 1), 'enrolling again removes the rank');
update atum_private.work_routes set route_epoch = route_epoch + 1 where device_service_id = pg_temp.mac(13);
select is(atum.work_relay_priority_read(:'owner'), pg_temp.answer(9, 14, 15, 1), 'switching Work off removes the rank');
delete from atum_private.work_routes where device_service_id = pg_temp.mac(14);
select is(atum.work_relay_priority_read(:'owner'), pg_temp.answer(10, 15, 1), 'losing its Work route removes the rank');
update atum_private.device_services set display_name = 'Renamed' where device_service_id = pg_temp.mac(15);
update atum_private.work_routes set updated_at = clock_timestamp() where device_service_id = pg_temp.mac(15);
select is(atum.work_relay_priority_read(:'owner'), pg_temp.answer(10, 15, 1), 'a rename or a heartbeat does not');
insert into atum_private.work_phone_company_hosts(device_service_id, company_principal) values (pg_temp.mac(15), :'company');
select is(atum.work_relay_priority_read(:'owner'), pg_temp.answer(10, 15, 1), 'a Mac that became a company host stays listed');
select is(pg_temp.err(format('select pg_temp.set_order(%L, 10, 15, 1)', :'owner')), 'P0001|matrix_denied|', 'but cannot be saved again');
select is(pg_temp.set_order(:'owner', 10, 1), pg_temp.answer(11, 1), 'and can be removed');

-- ── 5. Signed peer requests ──────────────────────────────────────────────────────────────────────────────────
create function pg_temp.key(n integer) returns text language sql as
  $$ select identity_key_id from atum_private.device_services where device_service_id = pg_temp.mac(n) $$;
create function pg_temp.input(p_op text, p_caller integer, p_target integer default null, p_route integer default 7,
  p_env uuid default '06750000-0000-4000-8000-0000000000e1') returns jsonb language sql as $$
  select jsonb_build_object('operation', 'work_desktop_peer_' || p_op, 'deviceServiceId', pg_temp.mac(p_caller))
    || case p_op when 'assertion_mint' then jsonb_build_object('targetDeviceServiceId', pg_temp.mac(p_target))
      when 'host_set' then jsonb_build_object('endpoint', 'https://mac' || p_caller || '.atumplatform.com', 'routeEpoch', p_route,
        'environmentId', p_env, 'expiresAtMs', floor(extract(epoch from clock_timestamp()) * 1000)::bigint + 600000)
      else '{}'::jsonb end $$;
create function pg_temp.proof(p_owner uuid, p_input jsonb, p_nonce text) returns jsonb language sql as $$
  select jsonb_build_object('owner', p_owner, 'operation', p_input->'operation', 'deviceServiceId', d.device_service_id,
    'enrollmentEpoch', d.enrollment_epoch, 'nonce', p_nonce, 'expiresAt', floor(extract(epoch from clock_timestamp()))::bigint + 60)
  from atum_private.device_services d where d.device_service_id = (p_input->>'deviceServiceId')::uuid $$;
create function pg_temp.signed(p_owner uuid, p_input jsonb, p_change jsonb default '{}', p_assertion uuid default null,
  p_nonce text default null, p_key text default null) returns jsonb language sql as $$
  select atum.work_desktop_peer_signed(p_owner, p_input,
    pg_temp.proof(p_owner, p_input, coalesce(p_nonce, replace(gen_random_uuid()::text, '-', ''))) || p_change,
    coalesce(p_key, (select identity_key_id from atum_private.device_services
      where device_service_id = (p_input->>'deviceServiceId')::uuid)), p_assertion) $$;
create function pg_temp.a(n integer) returns uuid language sql immutable as
  $$ select ('06750000-0000-4000-9000-' || lpad(n::text, 12, '0'))::uuid $$;
create function pg_temp.bindings() returns text language sql as
  $$ select coalesce(string_agg(right(assertion_id::text, 3)::integer::text, ',' order by assertion_id), '')
     from atum_private.work_desktop_peer_bindings $$;

set local role service_role;
select throws_ok(format('insert into atum_private.work_desktop_peer_nonces values (%L, %L, now())', pg_temp.mac(1), repeat('n', 32)),
  '42501', null, 'service_role cannot write a spent proof');
reset role;
select is(pg_temp.signed(:'owner', pg_temp.input('host_set', 2), p_nonce => repeat('n', 32)) - 'expiresAtMs',
  jsonb_build_object('ok', true, 'deviceServiceId', pg_temp.mac(2), 'enrollmentEpoch', 2, 'routeEpoch', 7,
    'environmentId', '06750000-0000-4000-8000-0000000000e1', 'endpoint', 'https://mac2.atumplatform.com'), 'a proven Mac publishes its address');
select is(pg_temp.signed(:'owner', pg_temp.input('host_clear', 2), p_nonce => repeat('n', 32)), '{"error": "proof_replayed"}'::jsonb,
  'the same proof never works twice, for any operation');
select is((select count(*) from atum_private.work_desktop_peer_hosts where device_service_id = pg_temp.mac(2)), 1::bigint,
  'and the replay changed nothing');
select is(pg_temp.signed(:'owner', pg_temp.input('host_clear', 1), p_nonce => repeat('n', 32)), '{"ok": true, "cleared": false}'::jsonb,
  'another Mac may use the same nonce');
select is(pg_temp.signed(:'owner', pg_temp.input('host_clear', 1), v::jsonb), '{"error": "bad_proof"}'::jsonb, 'bad proof: ' || what)
from (values ('expired', '{"expiresAt": 1000}'), ('no expiry', '{"expiresAt": null}'), ('text expiry', '{"expiresAt": "soon"}'),
  ('old epoch', '{"enrollmentEpoch": 1}'), ('short nonce', '{"nonce": "abc"}'), ('no nonce', '{"nonce": null}'),
  ('another operation', '{"operation": "work_desktop_peer_host_set"}'),
  ('another owner', '{"owner": "06750000-0000-4000-8000-0000000000c0"}'),
  ('another Mac', '{"deviceServiceId": "06750000-0000-4000-8000-000000000002"}')) t(what, v);
select is(pg_temp.signed(:'owner', pg_temp.input('host_clear', 1), p_key => pg_temp.key(2)), '{"error": "bad_proof"}'::jsonb,
  'bad proof: a key that is not the Mac''s current one');
select is(atum.work_desktop_peer_signed(:'owner', pg_temp.input('host_clear', 1), null, pg_temp.key(1), null), '{"error": "bad_proof"}'::jsonb,
  'bad proof: none');
select is((select count(*) from atum_private.work_desktop_peer_nonces where device_service_id = pg_temp.mac(1)), 1::bigint,
  'a bad proof spends nothing');
select is(atum.work_desktop_peer_signed(:'owner', v::jsonb, '{}', 'k', a::uuid), '{"error": "invalid"}'::jsonb, 'invalid: ' || what)
from (values
  ('no input', null, null), ('an empty input', '{}', null),
  ('the unsigned directory read', '{"operation": "work_desktop_peers_read", "deviceServiceId": "06750000-0000-4000-8000-000000000001"}', null),
  ('a bad Mac ID', '{"operation": "work_desktop_peer_host_clear", "deviceServiceId": "x"}', null),
  ('an assertion on a clear', '{"operation": "work_desktop_peer_host_clear", "deviceServiceId": "06750000-0000-4000-8000-000000000001"}', '06750000-0000-4000-9000-000000000001'),
  ('a mint without one', '{"operation": "work_desktop_peer_assertion_mint", "deviceServiceId": "06750000-0000-4000-8000-000000000001", "targetDeviceServiceId": "06750000-0000-4000-8000-000000000002"}', null),
  ('a mint without a target', '{"operation": "work_desktop_peer_assertion_mint", "deviceServiceId": "06750000-0000-4000-8000-000000000001"}', '06750000-0000-4000-9000-000000000001')
) t(what, v, a);
select is(pg_temp.signed(o::uuid, pg_temp.input('host_clear', n)), '{"error": "caller_denied"}'::jsonb, 'caller denied: ' || what)
from (values (:'owner', 31, 'another owner''s Mac'), (:'owner', 21, 'a revoked Mac'), (:'owner', 26, 'a device that is not a Mac'),
  (:'held', 41, 'the held App Review principal'), (:'suspended', 1, 'a suspended owner'), (:'company', 1, 'an organization')) t(o, n, what);
select is((select count(*) from atum_private.work_desktop_peer_nonces where device_service_id in (pg_temp.mac(21), pg_temp.mac(31), pg_temp.mac(41))),
  0::bigint, 'a denied caller spends nothing');

select is(pg_temp.signed(:'owner', pg_temp.input('assertion_mint', 1, 2), p_assertion => pg_temp.a(1))
    #- '{peers,0,lastSeenAt}' #- '{peers,0,host,expiresAtMs}',
  jsonb_build_object('ownerPrincipal', :'owner', 'callerId', pg_temp.mac(1), 'callerEpoch', 2, 'peers', jsonb_build_array(jsonb_build_object(
    'deviceServiceId', pg_temp.mac(2), 'displayName', 'Mac 2', 'enrollmentEpoch', 2, 'livenessState', 'online', 'companyRestricted', false,
    'host', jsonb_build_object('enrollmentEpoch', 2, 'endpoint', 'https://mac2.atumplatform.com', 'routeEpoch', 7,
      'environmentId', '06750000-0000-4000-8000-0000000000e1')))), 'a mint answers with the one target');
select is((select to_jsonb(b) - 'created_at' - 'expires_at' from atum_private.work_desktop_peer_bindings b where assertion_id = pg_temp.a(1)),
  jsonb_build_object('assertion_id', pg_temp.a(1), 'owner_principal', :'owner', 'caller_kind', 'desktop', 'caller_id', pg_temp.mac(1),
    'caller_epoch', 2, 'target_id', pg_temp.mac(2), 'target_enrollment_epoch', 2, 'route_epoch', 7,
    'environment_id', '06750000-0000-4000-8000-0000000000e1', 'mobile_session', null), 'and records exactly that');
select ok((select expires_at between now() + interval '29 days' and now() + interval '31 days'
  from atum_private.work_desktop_peer_bindings where assertion_id = pg_temp.a(1)), 'a binding lives thirty days');
select is(pg_temp.signed(:'owner', pg_temp.input('assertion_mint', 1, n), p_assertion => pg_temp.a(2))->'peers', '[]'::jsonb,
  'a mint says nothing about ' || what)
from (values (31, 'another owner''s Mac'), (21, 'a revoked Mac'), (99, 'an unknown Mac')) t(n, what);
select is(pg_temp.signed(:'owner', pg_temp.input('assertion_mint', 1, 3), p_assertion => pg_temp.a(2)) #> '{peers,0,host}', 'null'::jsonb,
  'a Mac without an address answers without one');
select is(pg_temp.signed(:'owner', pg_temp.input('assertion_mint', 1, 1), p_assertion => pg_temp.a(2)), '{"error": "target_same_device"}'::jsonb,
  'a Mac cannot pair with itself');
select is(pg_temp.signed(:'owner', pg_temp.input('assertion_mint', 1, 23), p_assertion => pg_temp.a(2)), '{"error": "company_host_restricted"}'::jsonb,
  'a company host is not a target');
select is(pg_temp.signed(:'owner', pg_temp.input('assertion_mint', 23, 2), p_assertion => pg_temp.a(2)), '{"error": "company_host_restricted"}'::jsonb,
  'a company host is not a caller');
select is(pg_temp.signed(:'owner', pg_temp.input('host_set', 23)), '{"error": "company_host_restricted"}'::jsonb, 'a company host cannot publish');
select is(pg_temp.signed(:'owner', pg_temp.input('host_clear', 23)), '{"ok": true, "cleared": false}'::jsonb, 'but may withdraw');
select is(pg_temp.bindings(), '1', 'none of those left a binding');

-- ── 6. Phones ────────────────────────────────────────────────────────────────────────────────────────────────
\set session '{"masUser": "01JABCDEFGHJKMNPQRSTVWXYZ0", "clientId": "01JABCDEFGHJKMNPQRSTVWXYZ1", "sessionIds": ["01JABCDEFGHJKMNPQRSTVWXYZ2"]}'
select is(pg_temp.err(format('select atum.work_mobile_sync_mint(%L, %L, %L, %L, %L)', :'owner', t, c, a, s)), 'P0001|matrix_invalid|invalid',
  'phone mint refuses ' || what)
from (values
  ('no target', null, pg_temp.a(90), pg_temp.a(3), :'session'), ('no phone', pg_temp.mac(2), null, pg_temp.a(3), :'session'),
  ('no assertion', pg_temp.mac(2), pg_temp.a(90), null, :'session'), ('a phone that is the target', pg_temp.mac(2), pg_temp.mac(2), pg_temp.a(3), :'session'),
  ('no session', pg_temp.mac(2), pg_temp.a(90), pg_temp.a(3), null), ('an empty session', pg_temp.mac(2), pg_temp.a(90), pg_temp.a(3), '{}'),
  ('an extra session key', pg_temp.mac(2), pg_temp.a(90), pg_temp.a(3), (:'session'::jsonb || '{"token": "x"}')::text),
  ('no session IDs', pg_temp.mac(2), pg_temp.a(90), pg_temp.a(3), (:'session'::jsonb || '{"sessionIds": []}')::text),
  ('a bad session ID', pg_temp.mac(2), pg_temp.a(90), pg_temp.a(3), (:'session'::jsonb || '{"sessionIds": ["x"]}')::text),
  ('a bad user', pg_temp.mac(2), pg_temp.a(90), pg_temp.a(3), (:'session'::jsonb || '{"masUser": "x"}')::text)) v(what, t, c, a, s);
select is(atum.work_mobile_sync_mint(p::uuid, pg_temp.mac(2), pg_temp.a(90), pg_temp.a(3), :'session'), '{"error": "caller_denied"}'::jsonb,
  'phone mint denies ' || what)
from (values (:'held', 'the held App Review principal'), (:'suspended', 'a suspended owner'), (:'company', 'an organization')) t(p, what);
set local role service_role;
select is(atum.work_mobile_sync_mint(:'owner', pg_temp.mac(2), pg_temp.a(90), pg_temp.a(3), :'session'),
  atum.work_mobile_sync_hosts(:'owner', pg_temp.mac(2)), 'a phone mint answers like 0669''s directory');
reset role;
select is((select to_jsonb(b) - 'created_at' - 'expires_at' from atum_private.work_desktop_peer_bindings b where assertion_id = pg_temp.a(3)),
  jsonb_build_object('assertion_id', pg_temp.a(3), 'owner_principal', :'owner', 'caller_kind', 'mobile', 'caller_id', pg_temp.a(90),
    'caller_epoch', 0, 'target_id', pg_temp.mac(2), 'target_enrollment_epoch', 2, 'route_epoch', 7,
    'environment_id', '06750000-0000-4000-8000-0000000000e1', 'mobile_session', :'session'::jsonb), 'and records the phone and its session');
select is(atum.work_mobile_sync_mint(:'owner', pg_temp.mac(n), pg_temp.a(90), pg_temp.a(4), :'session')->'hosts' = '[]'::jsonb, empty,
  'a phone mint for ' || what || ' binds nothing')
from (values (31, true, 'another owner''s Mac'), (3, false, 'a Mac without an address'), (23, false, 'a company host')) t(n, empty, what);
select is(pg_temp.bindings(), '1,3', 'only the two good mints are recorded');

-- ── 7. The check before each action ──────────────────────────────────────────────────────────────────────────
create function pg_temp.binding(n integer) returns jsonb language sql as $$
  select jsonb_build_object('assertionId', assertion_id, 'callerKind', caller_kind, 'callerId', caller_id, 'callerEpoch', caller_epoch,
    'targetEnrollmentEpoch', target_enrollment_epoch, 'routeEpoch', route_epoch, 'environmentId', environment_id)
  from atum_private.work_desktop_peer_bindings where assertion_id = pg_temp.a(n) $$;
create temp table said as select n, pg_temp.binding(n) as b from unnest(array[1, 3]) n;
create function pg_temp.check_peer(p_owner uuid, n integer, p_change jsonb default '{}', p_target integer default 2, p_key text default null)
returns jsonb language sql as $$
  select atum.work_desktop_peer_check(p_owner, pg_temp.mac(p_target), (select b from said where said.n = check_peer.n) || p_change,
    coalesce(p_key, pg_temp.key(p_target))) $$;
select b::text as desktop_binding, pg_temp.key(2) as target_key, pg_temp.mac(2) as target from said where n = 1 \gset
set local role service_role;
select is(atum.work_desktop_peer_check(:'owner', :'target', :'desktop_binding', :'target_key'),
  jsonb_build_object('ownerPrincipal', :'owner', 'binding', :'desktop_binding'::jsonb, 'session', null), 'a desktop peer is current');
reset role;
select is(pg_temp.check_peer(:'owner', 3), jsonb_build_object('ownerPrincipal', :'owner', 'binding', (select b from said where n = 3),
  'session', :'session'::jsonb), 'a phone peer is current and carries its session');
select is(pg_temp.check_peer(p::uuid, 1), '{"error": "caller_denied"}'::jsonb, 'check denies ' || what)
from (values (:'held', 'the held App Review principal'), (:'suspended', 'a suspended owner'), (:'company', 'an organization')) t(p, what);
select is(pg_temp.check_peer(:'other', 1), '{"error": "bad_proof"}'::jsonb, 'another owner cannot ask');
select is(pg_temp.check_peer(:'owner', 1, p_key => pg_temp.key(1)), '{"error": "bad_proof"}'::jsonb, 'only the target''s current key can ask');
select is(pg_temp.check_peer(:'owner', 1, p_target => 3), '{"error": "binding_revoked"}'::jsonb, 'another Mac learns nothing about it');
select is(pg_temp.check_peer(:'owner', 1, v::jsonb), '{"error": "binding_revoked"}'::jsonb, 'binding revoked: ' || what)
from (values ('unknown', '{"assertionId": "06750000-0000-4000-9000-000000000099"}'), ('a bad ID', '{"assertionId": "x"}'),
  ('another kind', '{"callerKind": "mobile"}'), ('another caller', '{"callerId": "06750000-0000-4000-8000-000000000003"}'),
  ('another caller epoch', '{"callerEpoch": 3}'), ('another enrollment', '{"targetEnrollmentEpoch": 1}'),
  ('another route', '{"routeEpoch": 8}'), ('another environment', '{"environmentId": "06750000-0000-4000-8000-0000000000e2"}'),
  ('an extra key', '{"scope": "all"}')) t(what, v);
select is(atum.work_desktop_peer_check(:'owner', pg_temp.mac(2), null, pg_temp.key(2)), '{"error": "binding_revoked"}'::jsonb, 'binding revoked: none');
select ok((select provolatile = 's' from pg_proc where oid = 'atum.work_desktop_peer_check(uuid,uuid,jsonb,text)'::regprocedure), 'the check cannot write');

-- ── 8. What ends a peer ──────────────────────────────────────────────────────────────────────────────────────
-- Each case runs in a savepoint against the same two peers: 1 is Mac 1 on Mac 2, 3 is a phone on Mac 2.
create function pg_temp.after(p_change text) returns text language plpgsql as $$
declare v text;
begin
  begin
    execute p_change;
    v := pg_temp.bindings();
    raise exception 'undo' using errcode = 'ZZ675';
  exception when sqlstate 'ZZ675' then null;
  end;
  return v;
end $$;
select is(pg_temp.after(sql), left_over, what)
from (values
  ('the target revoked', '', $$update atum_private.device_services set state = 'revoked', revoked_at = clock_timestamp(), revoke_seq = revoke_seq + 1 where device_service_id = pg_temp.mac(2)$$),
  ('the caller revoked ends only its own', '3', $$update atum_private.device_services set state = 'revoked', revoked_at = clock_timestamp(), revoke_seq = revoke_seq + 1 where device_service_id = pg_temp.mac(1)$$),
  ('the target enrolled again', '', $$update atum_private.device_services set enrollment_epoch = 3, rotated_at = clock_timestamp() where device_service_id = pg_temp.mac(2)$$),
  ('the caller enrolled again', '3', $$update atum_private.device_services set enrollment_epoch = 3, rotated_at = clock_timestamp() where device_service_id = pg_temp.mac(1)$$),
  ('the target switched Work off', '', $$update atum_private.work_routes set route_epoch = route_epoch + 1 where device_service_id = pg_temp.mac(2)$$),
  ('the target lost its Work route', '', $$delete from atum_private.work_routes where device_service_id = pg_temp.mac(2)$$),
  ('the target withdrew its address', '', $$select pg_temp.signed(owner_principal, pg_temp.input('host_clear', 2)) from atum_private.device_services where device_service_id = pg_temp.mac(2)$$),
  ('the target moved to another route', '', $$select pg_temp.signed(owner_principal, pg_temp.input('host_set', 2, p_route => 8)) from atum_private.device_services where device_service_id = pg_temp.mac(2)$$),
  ('the target moved to another environment', '', $$select pg_temp.signed(owner_principal, pg_temp.input('host_set', 2, p_env => pg_temp.a(77))) from atum_private.device_services where device_service_id = pg_temp.mac(2)$$),
  ('the target renewed the same address: both stay', '1,3', $$select pg_temp.signed(owner_principal, pg_temp.input('host_set', 2)) from atum_private.device_services where device_service_id = pg_temp.mac(2)$$),
  ('the target became a company host', '', $$insert into atum_private.work_phone_company_hosts(device_service_id, company_principal) values (pg_temp.mac(2), '06750000-0000-4000-8000-0000000000c0')$$),
  ('the caller became a company host', '3', $$insert into atum_private.work_phone_company_hosts(device_service_id, company_principal) values (pg_temp.mac(1), '06750000-0000-4000-8000-0000000000c0')$$),
  ('another Mac revoked: both stay', '1,3', $$update atum_private.device_services set state = 'revoked', revoked_at = clock_timestamp(), revoke_seq = revoke_seq + 1 where device_service_id = pg_temp.mac(3)$$)
) t(what, left_over, sql);
select is(pg_temp.bindings(), '1,3', 'every case was undone');

-- The later checks still hold if a row ever outlived its trigger.
savepoint later;
update atum_private.work_desktop_peer_hosts set expires_at = clock_timestamp() - interval '1 second' where device_service_id = pg_temp.mac(2);
select is(pg_temp.check_peer(:'owner', 1), '{"error": "target_unavailable"}'::jsonb, 'an expired address is unavailable, not revoked');
rollback to later;
update atum_private.work_desktop_peer_bindings set expires_at = clock_timestamp() - interval '1 second' where assertion_id = pg_temp.a(1);
select is(pg_temp.check_peer(:'owner', 1), '{"error": "binding_revoked"}'::jsonb, 'an old binding is revoked');
rollback to later;
create temp table outlived as select * from atum_private.work_desktop_peer_bindings;
insert into atum_private.work_phone_company_hosts(device_service_id, company_principal) values (pg_temp.mac(2), :'company');
insert into atum_private.work_desktop_peer_bindings select * from outlived on conflict do nothing;
select is(pg_temp.check_peer(:'owner', 1), '{"error": "company_host_restricted"}'::jsonb, 'a company host is refused before its address');
rollback to later;
create temp table outlived as select * from atum_private.work_desktop_peer_bindings;
update atum_private.device_services set enrollment_epoch = 3 where device_service_id = pg_temp.mac(1);
insert into atum_private.work_desktop_peer_bindings select * from outlived on conflict do nothing;
select is(pg_temp.check_peer(:'owner', 1), '{"error": "binding_revoked"}'::jsonb, 'an old caller enrollment is revoked');
select is(pg_temp.check_peer(:'owner', 3) ? 'error', false, 'which does not touch the phone');
rollback to later;
create temp table outlived as select * from atum_private.work_desktop_peer_bindings;
update atum_private.work_desktop_peer_hosts set route_epoch = 8 where device_service_id = pg_temp.mac(2);
insert into atum_private.work_desktop_peer_bindings select * from outlived on conflict do nothing;
select is(pg_temp.check_peer(:'owner', 1), '{"error": "binding_revoked"}'::jsonb, 'another live route is revoked');
rollback to later;

-- Account deletion keeps the principal row, so nothing here waits for a cascade.
select is(pg_temp.set_order(:'owner', 11, 2, 1), pg_temp.answer(12, 2, 1), 'an order to delete');
savepoint later;
insert into atum_private.account_deletion_requests(principal, idempotency_key, body_digest, recovery_bearer_hash, status_token_hash,
  mas_subject, completes_by, apple_code_presented)
values (:'owner', 'multimac-0675', repeat('a', 64), repeat('b', 64), repeat('c', 64), 'MultiMacOwnerA0675', clock_timestamp() + interval '1 day', false);
update atum.principals set state = 'deleting' where id = :'owner';
select is((select count(*) from atum_private.work_relay_priority where owner_principal = :'owner'), 0::bigint, 'account deletion erases the saved order');
select is(pg_temp.bindings(), '', 'and every peer');
select is(pg_temp.err(format('select pg_temp.set_order(%L, 0, 1)', :'owner')), 'P0001|matrix_denied|', 'and no order can be saved again');
select is(pg_temp.signed(:'owner', pg_temp.input('host_clear', 1)), '{"error": "caller_denied"}'::jsonb, 'nor a request signed');
rollback to later;

-- ── 9. Rollback and re-apply ─────────────────────────────────────────────────────────────────────────────────
\if :{?mac_down}
\set down `cat :'mac_down'`
\set up `cat :'mac_up'`
\else
\set down ''
\set up ''
\endif
select ok(:'down' <> '', 'the rollback was supplied (run this suite through scripts/run-model-policy-pgtap.sh)');
create function pg_temp.refused(p_change text, p_down text) returns text language plpgsql as $$
declare v text;
begin
  begin
    execute p_change;
    execute p_down;
    v := 'rolled back';
    raise exception 'undo' using errcode = 'ZZ675';
  exception when sqlstate 'ZZ675' then null; when others then v := sqlerrm;
  end;
  return v;
end $$;
-- A function's catalog row, and every trigger, column, constraint, index and grant of the tables 0675 touches.
create function pg_temp.fingerprint() returns text language sql as $$
  select md5(string_agg(x, E'\n' order by x)) from (
    select p.oid::regprocedure::text || pg_get_functiondef(p.oid) || p.proowner || coalesce(p.proacl::text, '') as x from pg_proc p
      where p.pronamespace in ('atum'::regnamespace, 'atum_private'::regnamespace) and p.prokind = 'f'
    union all select tgrelid::regclass || pg_get_triggerdef(oid) from pg_trigger where not tgisinternal
    union all select conrelid::regclass || conname || pg_get_constraintdef(oid) from pg_constraint
      where connamespace = 'atum_private'::regnamespace and conname !~ 'device_services_platform_check'
    union all select pg_get_indexdef(indexrelid) from pg_index where indrelid::regclass::text ~ '^atum_private'
    union all select oid::regclass || relrowsecurity::text || coalesce(relacl::text, '') from pg_class where relnamespace = 'atum_private'::regnamespace
  ) t $$;
select pg_temp.fingerprint() as installed \gset
create temp table saved as select * from atum_private.work_relay_priority;
-- What 0675 answers without a row, compared with 0668's own bodies once they are back.
delete from atum_private.work_relay_priority;
create temp table no_row as select 'a' as who, * from atum_private.work_mac_order(:'owner')
  union all select 'b', * from atum_private.work_mac_order(:'other');
select atum_private.work_snapshot_revision(:'owner') as no_row_revision \gset
insert into atum_private.work_relay_priority select * from saved;

select is(pg_temp.refused('select 1', :'down'),
  '0675 rollback refused: saved Mac orders are not set aside in atum_private.work_relay_priority_kept', 'a saved order is not lost');
select is(pg_temp.refused('create table atum_private.work_relay_priority_kept as select owner_principal, device_order, revision + 1 as revision, updated_at from atum_private.work_relay_priority', :'down'),
  '0675 rollback refused: atum_private.work_relay_priority_kept is not a copy of the saved Mac orders', 'a wrong copy is refused');
create table atum_private.work_relay_priority_kept as table atum_private.work_relay_priority;
revoke all on atum_private.work_relay_priority_kept from public, anon, authenticated, service_role;
select is(pg_temp.refused('select 1', :'down'), '0675 rollback refused: a spent proof has not expired', 'a spent proof is not forgotten');
update atum_private.work_desktop_peer_nonces set expires_at = clock_timestamp() - interval '1 second';
select is(pg_temp.refused('select 1', :'down'), '0675 rollback refused: live peer bindings exist', 'live peers are ended first');
delete from atum_private.work_desktop_peer_bindings;
select is(pg_temp.refused(change, :'down'), '0675 rollback refused: ' || why, 'refuses: ' || what)
from (values
  ('a changed body', 'atum.work_relay_priority_read(uuid) changed after 0675',
    $$create or replace function atum.work_relay_priority_read(p_owner uuid) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as 'begin return null; end'$$),
  ('a later grant', 'atum.work_relay_priority_set(uuid,jsonb) changed after 0675',
    'grant execute on function atum.work_relay_priority_set(uuid, jsonb) to authenticated'),
  ('a moved search_path', 'atum_private.work_mac_order(uuid) changed after 0675',
    'alter function atum_private.work_mac_order(uuid) set search_path = public'),
  ('a security change', 'atum_private.work_mac_order(uuid) changed after 0675', 'alter function atum_private.work_mac_order(uuid) security definer'),
  ('a new column', 'a table changed after 0675', 'alter table atum_private.work_relay_priority add column note text'),
  ('a new trigger', 'a trigger was added to a 0675 table',
    'create trigger later before update on atum_private.work_relay_priority for each row execute function suppress_redundant_updates_trigger()'),
  ('a later function', 'atum_private.later_0676() depends on 0675',
    $$create function atum_private.later_0676() returns bigint language sql as 'select count(*) from atum_private.work_relay_priority'$$)
) t(what, why, change);
select is(pg_temp.refused('create view atum_private.later_0676 as select * from atum_private.work_relay_priority', :'down'),
  'cannot drop table atum_private.work_relay_priority because other objects depend on it', 'refuses: a later view');
select is(pg_temp.fingerprint() <> :'installed', true, 'the set-aside table is visible to the fingerprint');

select lives_ok(:'down', 'the rollback runs');
select is((select string_agg(md5(prosrc), ',' order by proname) from pg_proc
    where oid in ('atum_private.work_mac_order(uuid)'::regprocedure, 'atum_private.work_snapshot_revision(uuid,uuid[])'::regprocedure)),
  '1578c7a16168119497bc0d1608651e4b,c9cff111869fd82e3a764b27429701bd', '0668''s two bodies are back');
select is((select count(*) from rpc where to_regprocedure(signature) is not null)
  + (select count(*) from pg_trigger where tgname like 'work_multimac_%')
  + (select count(*) from pg_class where relname ~ '^work_(relay_priority|desktop_peer_nonces|desktop_peer_bindings)$' and relnamespace = 'atum_private'::regnamespace),
  0::bigint, 'nothing of 0675 is left');
select results_eq(format('select * from atum_private.work_mac_order(%L) order by ord', o), format('select device_service_id, ord from no_row where who = %L order by ord', who),
  '0668 itself orders owner ' || who || ' exactly as 0675 did without a row')
from (values (:'owner', 'a'), (:'other', 'b')) t(o, who);
select is(atum_private.work_snapshot_revision(:'owner'), :no_row_revision, 'and gives the same snapshot revision');
select is(pg_temp.err(:'down'), 'P0001|0675 rollback refused: 0675 is not installed|', 'a second rollback is refused');

savepoint later;
select lives_ok(:'up', '0675 applies again');
select results_eq('select * from atum_private.work_relay_priority', 'select * from saved', 'and takes the saved orders back unchanged');
select is(to_regclass('atum_private.work_relay_priority_kept'), null, 'and drops the copy');
select is(pg_temp.fingerprint(), :'installed', 'and restores every function, trigger, constraint, index and grant');
select is(pg_temp.err(:'up'), 'P0001|0675 is already applied|', 'a second apply is refused');
rollback to later;
-- Mac 2 leaves while 0675 is away. Nothing prunes it until the order returns.
update atum_private.device_services set state = 'revoked', revoked_at = clock_timestamp(), revoke_seq = revoke_seq + 1
  where device_service_id = pg_temp.mac(2);
select lives_ok(:'up', '0675 applies again after a Mac left');
select is(atum.work_relay_priority_read(:'owner'), pg_temp.answer(13, 1), 'and the Mac that left is gone from the order');
rollback to later;
create or replace function atum_private.work_mac_order(p_owner uuid) returns table(device_service_id uuid, ord bigint)
  language plpgsql stable set search_path = pg_catalog, pg_temp as 'begin return; end';
select is(pg_temp.err(:'up'), 'P0001|0675 predecessor drift: atum_private.work_mac_order(uuid)|', '0675 refuses another predecessor');

select * from finish();
rollback;
