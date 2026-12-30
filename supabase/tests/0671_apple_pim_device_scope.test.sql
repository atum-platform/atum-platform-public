begin;
update atum_private.mac_route_settings set host_prefix = '', host_suffix = '.mac.atumplatform.com';
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(17);

-- Public halves of the spec/device-service/v1 throwaway test keys.
select set_config('k.mb_id','MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEn7MS_Ta1NcBesRiLAERvMa8mF_C4HIXDTWMQNKoAG53QotMH0l6fM9PMoM3sLL9Fss8ZWenswDiW5Fod98NpNg',true);
select set_config('k.mb_ap','MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEzQA1jzcQW-YCPTcj-Z8_Jl0nUInMgICzWUqAudHJQ70kwSRyJu8CrB760jBeO10g_h2M4NNBV3kr-Km2RkhBtQ',true);
select set_config('k.mb_ap2','MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAECczTtNUE5QbVLy65I60lyJ_cjDLL4nFQN8I2TH3AI7AiP9IPQTGRRFj3RF77CfWHYrJTX8lXovFbK80Ur6tMHA',true);
select set_config('k.mini_id','MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEQjVU63wiflmWvfQGcrpZ_2nNjK_mwvrtTqbUQ8fVSkTz1_RCyb2FY3zROKJsO5T9yl3liwfz7e1gS9RBa1P7jQ',true);
select set_config('k.mini_ap','MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEmRpzTFmWVhaYPuSty6mKPRcwbM_urMiepxgWvwaDamsDupvmPmJDdrTWQwiQvRq9SIZjZgPCMQzGT2SqrYXECw',true);
select set_config('k.ctrl','MCowBQYDK2VwAyEAnrQg2n17oVay5fm66qtS9evHUu664MYQ6tZNNndIgIY',true);

create function pg_temp.unb64u(t text) returns bytea language sql immutable as $$
  select decode(translate(t,'-_','+/')||repeat('=',(4-length(t)%4)%4),'base64') $$;
create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text; v_detail text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text,v_detail=pg_exception_detail;
  return v_state||':'||v_msg||coalesce(':'||nullif(v_detail,''),'');
end $$;

-- 1. Privileges and search_path invariants match 0180 + standing rules.
select ok(
  not has_table_privilege('service_role','atum_private.device_services','SELECT')
  and not has_function_privilege('public','atum.device_service_enroll(uuid,jsonb,boolean)','EXECUTE')
  and not has_function_privilege('anon','atum.device_service_enroll(uuid,jsonb,boolean)','EXECUTE')
  and not has_function_privilege('authenticated','atum.device_service_enroll(uuid,jsonb,boolean)','EXECUTE')
  and has_function_privilege('service_role','atum.device_service_enroll(uuid,jsonb,boolean)','EXECUTE'),
  '0671 preserves private table privileges and service_role-only EXECUTE on device_service_enroll'
);

select ok(
  exists (
    select 1 from pg_proc p
    where p.oid = 'atum.device_service_enroll(uuid,jsonb,boolean)'::regprocedure
      and p.prosecdef is true
      and 'search_path=""' = any(p.proconfig)
  ),
  'device_service_enroll is SECURITY DEFINER with explicit empty search_path'
);

-- Seed controller key, owner principal, and cloud executor enrollment for list/native checks.
insert into atum_private.cloud_controllers(id) values('67100000-0000-4000-8000-0000000000c1');
insert into atum_private.cloud_controller_credentials(controller,digest)
  values('67100000-0000-4000-8000-0000000000c1',repeat('a',64));
insert into atum_private.cloud_controller_signing_keys(key_id,controller,public_key,state,created_at)
  values(atum_private.key_id(pg_temp.unb64u(current_setting('k.ctrl'))),'67100000-0000-4000-8000-0000000000c1',
    pg_temp.unb64u(current_setting('k.ctrl')),'active','2026-12-21T00:00:00Z');
select set_config('t.owner',(atum.matrix_resolve_principal('https://pim671.test/','owner')->>'principal'),true);

create function pg_temp.body(p_id uuid, p_epoch int, p_id_key text, p_ap_key text, p_device text, p_scopes jsonb, p_extra jsonb default '{}')
returns jsonb language sql as $$
  select jsonb_build_object(
    'deviceServiceId', p_id::text,
    'displayName', 'MacBook Pro',
    'platform', 'macos',
    'osVersion', '26.6.2',
    'identityKey', p_id_key,
    'approvalKey', p_ap_key,
    'matrix', jsonb_build_object('userId','@owner-671:atumplatform.com','deviceId',p_device,'fingerprint','aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho'),
    'enrollmentEpoch', p_epoch,
    'scopes', p_scopes,
    'controllerKeys', jsonb_build_array('plJGzaJ5hHeUynWfTlm_C9mDvu1-KPgOm21oBLYWsxg'),
    'issuedAt', 1797818400000
  ) || p_extra
$$;

-- 2. Existing 4-scope enrollment works identically.
select is(
  atum.device_service_enroll(
    current_setting('t.owner')::uuid,
    pg_temp.body('67100000-0000-4000-8000-000000000001'::uuid, 1, current_setting('k.mb_id'), current_setting('k.mb_ap'),
      'MACLEGACY4', jsonb_build_array('terminal','files','computer','send_file')),
    false
  )->'record'->'scopes',
  '["terminal","files","computer","send_file"]'::jsonb,
  'legacy 4-scope enrollment continues to work identically'
);

-- 3. Rotating legacy 4-scope device to add 'apple_pim' (5 scopes) succeeds.
select is(
  atum.device_service_enroll(
    current_setting('t.owner')::uuid,
    pg_temp.body('67100000-0000-4000-8000-000000000001'::uuid, 2, current_setting('k.mb_id'), current_setting('k.mb_ap2'),
      'MACLEGACY4', jsonb_build_array('terminal','files','computer','send_file','apple_pim'),
      jsonb_build_object('previousApprovalKid', atum_private.key_id(pg_temp.unb64u(current_setting('k.mb_ap'))))),
    true
  )->'record'->'scopes',
  '["terminal","files","computer","send_file","apple_pim"]'::jsonb,
  'rotating a device to include all 5 scopes including apple_pim succeeds'
);

-- 4. Standalone 'apple_pim' scope enrollment (without terminal) succeeds.
select is(
  atum.device_service_enroll(
    current_setting('t.owner')::uuid,
    pg_temp.body('67100000-0000-4000-8000-000000000002'::uuid, 1, current_setting('k.mini_id'), current_setting('k.mini_ap'),
      'MACPIMONLY', jsonb_build_array('apple_pim')),
    false
  )->'record'->'scopes',
  '["apple_pim"]'::jsonb,
  'apple_pim-only device enrollment succeeds'
);

-- 5. device_services_list serializes both 5-scope and apple_pim-only rows.
select is(
  (select count(*) from jsonb_array_elements(atum.device_services_list(current_setting('t.owner')::uuid)->'deviceServices') row
   where row->'scopes' ? 'apple_pim'),
  2::bigint,
  'device_services_list returns apple_pim scopes for enrolled devices'
);

-- 6. nativeSsh still strictly requires 'terminal' in scopes:
--    Prepare mac_routes and activate SSH columns on both devices, then verify device_native_ssh().
insert into atum_private.mac_routes(device, owner, label, tunnel_id, dns_id, state)
values
  ('67100000-0000-4000-8000-000000000001'::uuid, current_setting('t.owner')::uuid, repeat('a', 32), '67100000-0000-4000-8000-000000000101', repeat('1', 32), 'prepared'),
  ('67100000-0000-4000-8000-000000000002'::uuid, current_setting('t.owner')::uuid, repeat('b', 32), '67100000-0000-4000-8000-000000000102', repeat('2', 32), 'prepared');

update atum_private.device_services
set ssh_host = case when device_service_id = '67100000-0000-4000-8000-000000000001'::uuid
      then repeat('a', 32) || '.mac.atumplatform.com' else repeat('b', 32) || '.mac.atumplatform.com' end,
    ssh_user = 'atum_mac',
    ssh_host_key = 'ssh-ed25519 ' || encode(decode('0000000b7373682d6564323535313900000020' || repeat('11', 32), 'hex'), 'base64'),
    ssh_epoch = enrollment_epoch,
    ssh_state = 'active',
    ssh_updated_at = clock_timestamp()
where device_service_id in (
  '67100000-0000-4000-8000-000000000001'::uuid,
  '67100000-0000-4000-8000-000000000002'::uuid
);

select is(
  (select atum_private.device_native_ssh(d)->>'host'
   from atum_private.device_services d
   where d.device_service_id = '67100000-0000-4000-8000-000000000001'::uuid),
  repeat('a', 32) || '.mac.atumplatform.com',
  '5-scope device with terminal + apple_pim exposes nativeSsh'
);

select is(
  (select atum_private.device_native_ssh(d)
   from atum_private.device_services d
   where d.device_service_id = '67100000-0000-4000-8000-000000000002'::uuid),
  null::jsonb,
  'apple_pim-only device without terminal never exposes nativeSsh'
);

-- 7. Fail-closed validation in device_service_enroll: unknown, duplicate, empty, >5 scopes rejected.
select is(
  pg_temp.err(format(
    'select atum.device_service_enroll(%L,%L,false)',
    current_setting('t.owner'),
    pg_temp.body('67100000-0000-4000-8000-000000000003'::uuid, 1, current_setting('k.mb_id'), current_setting('k.mb_ap'),
      'MACBAD1', jsonb_build_array('apple_pim', 'apple_script'))
  )),
  'P0001:matrix_invalid:invalid',
  'unknown scope apple_script fails closed'
);

select is(
  pg_temp.err(format(
    'select atum.device_service_enroll(%L,%L,false)',
    current_setting('t.owner'),
    pg_temp.body('67100000-0000-4000-8000-000000000003'::uuid, 1, current_setting('k.mb_id'), current_setting('k.mb_ap'),
      'MACBAD2', jsonb_build_array('terminal', 'osascript'))
  )),
  'P0001:matrix_invalid:invalid',
  'unknown scope osascript fails closed'
);

select is(
  pg_temp.err(format(
    'select atum.device_service_enroll(%L,%L,false)',
    current_setting('t.owner'),
    pg_temp.body('67100000-0000-4000-8000-000000000003'::uuid, 1, current_setting('k.mb_id'), current_setting('k.mb_ap'),
      'MACBAD3', jsonb_build_array('apple_pim', 'apple_pim'))
  )),
  'P0001:matrix_invalid:invalid',
  'duplicate apple_pim scope fails closed'
);

select is(
  pg_temp.err(format(
    'select atum.device_service_enroll(%L,%L,false)',
    current_setting('t.owner'),
    pg_temp.body('67100000-0000-4000-8000-000000000003'::uuid, 1, current_setting('k.mb_id'), current_setting('k.mb_ap'),
      'MACBAD4', '[]'::jsonb)
  )),
  'P0001:matrix_invalid:invalid',
  'empty scopes array fails closed'
);

select is(
  pg_temp.err(format(
    'select atum.device_service_enroll(%L,%L,false)',
    current_setting('t.owner'),
    pg_temp.body('67100000-0000-4000-8000-000000000003'::uuid, 1, current_setting('k.mb_id'), current_setting('k.mb_ap'),
      'MACBAD5', jsonb_build_array('terminal','files','computer','send_file','apple_pim','extra'))
  )),
  'P0001:matrix_invalid:invalid',
  '6 scopes fails closed'
);

-- 8. Direct table CHECK constraint enforcement (defense in depth).
select throws_ok(
  $$update atum_private.device_services
    set scopes = array['apple_pim','unknown_scope']::text[]
    where device_service_id = '67100000-0000-4000-8000-000000000002'::uuid$$,
  '23514',
  null,
  'table check constraint rejects unknown scope directly'
);

select throws_ok(
  $$update atum_private.device_services
    set scopes = array[]::text[]
    where device_service_id = '67100000-0000-4000-8000-000000000002'::uuid$$,
  '23514',
  null,
  'table check constraint rejects empty scopes array directly'
);

select throws_ok(
  $$update atum_private.device_services
    set scopes = array['terminal','files','computer','send_file','apple_pim','terminal']::text[]
    where device_service_id = '67100000-0000-4000-8000-000000000002'::uuid$$,
  '23514',
  null,
  'table check constraint rejects >5 scopes directly'
);

-- 9. Client-trust invariant: client-supplied server fields still rejected.
select is(
  pg_temp.err(format(
    'select atum.device_service_enroll(%L,%L,false)',
    current_setting('t.owner'),
    pg_temp.body('67100000-0000-4000-8000-000000000003'::uuid, 1, current_setting('k.mb_id'), current_setting('k.mb_ap'),
      'MACBAD6', jsonb_build_array('apple_pim'), '{"state":"active"}'::jsonb)
  )),
  'P0001:matrix_invalid:invalid',
  'client-supplied server column state still rejected with apple_pim'
);

select * from finish();
rollback;
