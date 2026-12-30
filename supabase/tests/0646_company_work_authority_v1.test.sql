-- REQ-SPACE-WORK-SPLIT-01 Phase 2 · Wave P1 (migration 0646): company Work authority.
-- Proves the client-trust boundary, the designation lifecycle and its partial unique indexes, the Personal
-- exclusion floor (§4.4, R4-2), the role matrix with the G-ACP hold, tickets, the company payer, custodian loss
-- and cleanup obligations (R4-1), Member S10, the company lifecycle, and both rollback units with a reapply.
--
-- scripts/run-model-policy-pgtap.sh supplies transaction-free cw_down1, cw_down2 and cw_up for
-- the rollback section, plus cw_pre_down for databases with 0672. Direct runs skip that section.
\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();

-- ── 1. Schema, RLS, grants, jobs and guarded replaces ────────────────────────────────────────────────────────────

select ok(
  c.relrowsecurity
  and not has_table_privilege('public', c.oid, 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('anon', c.oid, 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('authenticated', c.oid, 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE')
  and not has_table_privilege('service_role', c.oid, 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('ledger_service', c.oid, 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('atum_drive_ingress', c.oid, 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('atum_ratelimit_preparer', c.oid, 'SELECT,INSERT,UPDATE,DELETE'),
  'atum_private.' || c.relname || ' has RLS enabled and no client or service table grant')
from pg_class c join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'atum_private' and c.relkind = 'r'
  and (c.relname like 'company\_work\_%' or c.relname = 'work_floor_predecessors')
order by c.relname;

select is((select count(*) from pg_class c join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'atum_private' and c.relkind = 'r' and c.relname like 'company\_work\_%'), 13::bigint,
  'the thirteen company Work tables exist');

select ok(
  p.prosecdef and p.proconfig @> array['search_path=pg_catalog, pg_temp']
  and has_function_privilege('service_role', p.oid, 'EXECUTE')
  and not has_function_privilege('public', p.oid, 'EXECUTE')
  and not has_function_privilege('anon', p.oid, 'EXECUTE')
  and not has_function_privilege('authenticated', p.oid, 'EXECUTE')
  and not has_function_privilege('ledger_service', p.oid, 'EXECUTE')
  and not has_function_privilege('atum_drive_ingress', p.oid, 'EXECUTE')
  and not has_function_privilege('atum_ratelimit_preparer', p.oid, 'EXECUTE'),
  'atum.' || p.proname || ' is SECURITY DEFINER with a pinned search_path, service_role only')
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'atum' and (p.proname like 'company\_work\_%' or p.proname = 'work_floor_read')
  and p.proname not in ('company_work_model_reserve', 'company_work_model_charge')
order by p.proname;

select is((select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'atum' and (p.proname like 'company\_work\_%' or p.proname = 'work_floor_read')
    and p.proname not in ('company_work_admitted', 'company_work_client_identity_admitted', 'company_work_capabilities_list')), 26::bigint,
  'all 26 callable functions of §10.1 exist');

-- The two gateway functions are granted as the cloud reserve and charge functions are.
select ok(
  (select prosecdef from pg_proc where oid = 'atum.company_work_model_reserve(text,text,text,bigint)'::regprocedure)
  and has_function_privilege('ledger_service', 'atum.company_work_model_reserve(text,text,text,bigint)', 'EXECUTE')
    = has_function_privilege('ledger_service', 'atum.cloud_admission_model_reserve(uuid,text,text,bigint)', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.company_work_model_reserve(text,text,text,bigint)', 'EXECUTE')
    = has_function_privilege('service_role', 'atum.cloud_admission_model_reserve(uuid,text,text,bigint)', 'EXECUTE')
  and has_function_privilege('ledger_service', 'atum.company_work_model_reserve(text,text,text,bigint)', 'EXECUTE'),
  'company_work_model_reserve carries the cloud model-reserve grants (gateway login included)');
select ok(
  (select prosecdef from pg_proc where oid = 'atum.company_work_model_charge(uuid,text,bigint)'::regprocedure)
  and has_function_privilege('ledger_service', 'atum.company_work_model_charge(uuid,text,bigint)', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.company_work_model_charge(uuid,text,bigint)', 'EXECUTE')
    = has_function_privilege('service_role', 'atum.cloud_admission_charge(uuid,text,bigint)', 'EXECUTE')
  and not has_function_privilege('anon', 'atum.company_work_model_charge(uuid,text,bigint)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum.company_work_model_charge(uuid,text,bigint)', 'EXECUTE'),
  'company_work_model_charge carries the cloud charge grants (gateway login only)');

select ok(
  not has_function_privilege('public', p.oid, 'EXECUTE') and not has_function_privilege('anon', p.oid, 'EXECUTE')
  and not has_function_privilege('authenticated', p.oid, 'EXECUTE')
  and not has_function_privilege('service_role', p.oid, 'EXECUTE')
  and not has_function_privilege('ledger_service', p.oid, 'EXECUTE'),
  'atum_private.' || p.proname || ' has no execute grant')
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'atum_private' and (p.proname like 'company\_work\_%' or p.proname like 'work\_floor\_%'
  or p.proname in ('work_device_company_host', 'work_project_company_claim'))
order by p.proname;

select is((select count(*) from cron.job where jobname in ('atum-company-work-runs', 'atum-company-work-retention')),
  2::bigint, 'both scheduled jobs are registered');
select is((select count(*) from atum_private.work_floor_predecessors), 4::bigint,
  'Unit 2 stored the four Work writer predecessors');
select is((select count(*) from atum_private.company_work_predecessors), 3::bigint,
  'Unit 1 stored the two stale-job predecessors and the S10 erase predecessor');
select ok(position('perform atum_private.drive_write_erase_principal(p);' || E'\n perform atum_private.company_work_erase_principal(p);'
  in pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure)) > 0,
  'S10 erase calls company_work_erase_principal after the 0644 hook');
select ok(position('company_work_runs' in pg_get_functiondef(f::regprocedure)) > 0, f || ' skips Work run holds')
from unnest(array['ledger.release_stale_holds(interval,integer)', 'ledger.settle_stale_usage_hold(interval)']) f;
select is((select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'atum' and p.proname in ('device_service_work_enroll', 'device_service_work_mac_event',
    'device_service_work_grant_carry', 'device_service_work_t3_mcp_set')
    and length(p.prosrc) - length(replace(p.prosrc, 'work_floor_guard', '')) = length('work_floor_guard')), 4::bigint,
  'each of the three Work writers and MCP set calls the floor guard exactly once');

-- anon and authenticated cannot call or read anything.
set local role anon;
select throws_ok($$select atum.company_work_read(gen_random_uuid(), gen_random_uuid())$$, '42501', null, 'anon cannot call company_work_read');
select throws_ok($$select atum.work_floor_read(gen_random_uuid(), gen_random_uuid())$$, '42501', null, 'anon cannot call work_floor_read');
reset role;
set local role authenticated;
select throws_ok($$select atum.company_work_ticket_issue(gen_random_uuid(), gen_random_uuid(), 'Reply', '{}', repeat('a',64), 'k')$$, '42501', null, 'authenticated cannot issue a ticket');
select throws_ok($$select atum.company_work_model_reserve(repeat('a',64), 'k', 'm', 1)$$, '42501', null, 'authenticated cannot use the gateway reserve');
select throws_ok($$select count(*) from atum_private.company_work_actions$$, '42501', null, 'authenticated cannot read the action ledger');
reset role;
set local role service_role;
select throws_ok($$select atum.company_work_model_charge(gen_random_uuid(), 'k', 1)$$, '42501', null, 'service_role cannot call the gateway-only charge');
select throws_ok($$select count(*) from atum_private.company_work_designations$$, '42501', null, 'service_role cannot read designations directly');
reset role;

-- ── 2. Fixture ───────────────────────────────────────────────────────────────────────────────────────────────────

select set_config('cw.issuer', 'https://auth.atumplatform.com/', true);
select
  (atum.matrix_resolve_principal(current_setting('cw.issuer'), 'CwOwner0646')->>'principal') as owner_id,
  (atum.matrix_resolve_principal(current_setting('cw.issuer'), 'CwAdmin0646')->>'principal') as admin_id,
  (atum.matrix_resolve_principal(current_setting('cw.issuer'), 'CwAdminOff0646')->>'principal') as admin_off,
  (atum.matrix_resolve_principal(current_setting('cw.issuer'), 'CwMemberA0646')->>'principal') as member_a,
  (atum.matrix_resolve_principal(current_setting('cw.issuer'), 'CwMemberOff0646')->>'principal') as member_off,
  (atum.matrix_resolve_principal(current_setting('cw.issuer'), 'CwErase0646')->>'principal') as member_e,
  (atum.matrix_resolve_principal(current_setting('cw.issuer'), 'CwInvited0646')->>'principal') as invited_id,
  (atum.matrix_resolve_principal(current_setting('cw.issuer'), 'CwSusp0646')->>'principal') as susp_id,
  (atum.matrix_resolve_principal(current_setting('cw.issuer'), 'CwOutsider0646')->>'principal') as outsider_id
\gset
select atum.matrix_human_user_record(p::uuid, current_setting('cw.issuer'), s, '@' || lower(s) || ':atumplatform.com')
from (values (:'owner_id', 'CwOwner0646'), (:'admin_id', 'CwAdmin0646'), (:'admin_off', 'CwAdminOff0646'),
  (:'member_a', 'CwMemberA0646'), (:'member_off', 'CwMemberOff0646'), (:'member_e', 'CwErase0646'),
  (:'invited_id', 'CwInvited0646'), (:'susp_id', 'CwSusp0646'), (:'outsider_id', 'CwOutsider0646')) v(p, s);

with orgs as (insert into atum.principals(kind) values ('organization'), ('organization'), ('organization') returning id),
numbered as (select id, row_number() over (order by id) rn from orgs)
select max(case when rn = 1 then id::text end) as co, max(case when rn = 2 then id::text end) as co_b,
  max(case when rn = 3 then id::text end) as co_c from numbered \gset
insert into atum_private.company_workspaces(principal, issuer, display_name, owner, created_by) values
  (:'co', current_setting('cw.issuer'), 'Work Co 0646', :'owner_id', :'owner_id'),
  (:'co_b', current_setting('cw.issuer'), 'Other Co 0646', :'outsider_id', :'outsider_id'),
  (:'co_c', current_setting('cw.issuer'), 'Closing Co 0646', :'outsider_id', :'outsider_id');
insert into atum_private.company_memberships(company, member, role, state, invited_by, accepted_at) values
  (:'co', :'owner_id', 'admin', 'active', :'owner_id', now()),
  (:'co', :'admin_id', 'admin', 'active', :'owner_id', now()),
  (:'co', :'admin_off', 'admin', 'active', :'owner_id', now()),
  (:'co', :'member_a', 'member', 'active', :'owner_id', now()),
  (:'co', :'member_off', 'member', 'active', :'owner_id', now()),
  (:'co', :'member_e', 'member', 'active', :'owner_id', now()),
  (:'co', :'susp_id', 'member', 'active', :'owner_id', now()),
  (:'co', :'invited_id', 'member', 'invited', :'owner_id', null),
  (:'co_b', :'outsider_id', 'admin', 'active', :'outsider_id', now()),
  (:'co_b', :'owner_id', 'admin', 'active', :'outsider_id', now()),
  (:'co_c', :'outsider_id', 'admin', 'active', :'outsider_id', now());
select '06460000-0000-4000-8000-0000000000a1' as proj, '06460000-0000-4000-8000-0000000000a2' as proj2,
  '06460000-0000-4000-8000-0000000000b1' as proj_b, '06460000-0000-4000-8000-0000000000c1' as proj_c \gset
insert into atum_private.company_projects(id, company, display_name, created_by) values
  (:'proj', :'co', 'Work Project', :'owner_id'), (:'proj2', :'co', 'Second Project', :'owner_id'),
  (:'proj_b', :'co_b', 'Other Project', :'outsider_id'), (:'proj_c', :'co_c', 'Closing Project', :'outsider_id');
insert into atum_private.company_project_members(company, project, member) values
  (:'co', :'proj', :'owner_id'), (:'co', :'proj', :'admin_id'), (:'co', :'proj', :'member_a'),
  (:'co', :'proj', :'member_e'), (:'co', :'proj', :'susp_id'), (:'co', :'proj2', :'owner_id'),
  (:'co_b', :'proj_b', :'owner_id'), (:'co_b', :'proj_b', :'outsider_id'), (:'co_c', :'proj_c', :'outsider_id');
update atum.principals set state = 'suspended' where id = :'susp_id';
update atum_private.company_funding_policy set enabled = true, task_limit = 1000, company_daily_limit_micro_protons = null
  where company in (:'co', :'co_b', :'co_c');
select atum.company_funding_credit(:'co', 100000, 'cw-0646-a', gen_random_uuid());
select atum.company_funding_credit(:'co_c', 100000, 'cw-0646-c', gen_random_uuid());

create function pg_temp.p256_b64u(p_seed text) returns text language sql immutable as $$
  select atum_private.b64u('\x3059301306072a8648ce3d020106082a8648ce3d03010703420004'::bytea
    || extensions.digest(p_seed || ':x', 'sha256') || extensions.digest(p_seed || ':y', 'sha256'))
$$;
create function pg_temp.make_mac(p_owner uuid, p_device uuid, p_seed text) returns void language plpgsql as $$
declare
  v_id bytea := atum_private.p256_spki(pg_temp.p256_b64u(p_seed || ':id'));
  v_ap bytea := atum_private.p256_spki(pg_temp.p256_b64u(p_seed || ':ap'));
begin
  insert into atum_private.device_services(device_service_id, owner_principal, display_name, platform, os_version,
      identity_key_spki, identity_key_id, approval_key_spki, approval_key_id, matrix_user_id, matrix_device_id,
      matrix_fingerprint, enrollment_epoch, scopes, pinned_controller_keys, state)
    values (p_device, p_owner, 'Mac ' || p_seed, 'macos', '15.2', v_id, atum_private.key_id(v_id), v_ap,
      atum_private.key_id(v_ap), '@mac_' || p_seed || ':atumplatform.com', 'DEV_' || replace(p_device::text, '-', ''),
      repeat('A', 43), 1, array['terminal'], array[repeat('K', 43)], 'active');
end $$;
select '06460000-0000-4000-8000-00000000d001' as host_mac, '06460000-0000-4000-8000-00000000d002' as owner_mac2,
  '06460000-0000-4000-8000-00000000d003' as admin_mac, '06460000-0000-4000-8000-00000000d004' as member_mac,
  '06460000-0000-4000-8000-00000000d005' as erase_mac, '06460000-0000-4000-8000-00000000d006' as outsider_mac,
  '06460000-0000-4000-8000-00000000d007' as off_mac, '06460000-0000-4000-8000-00000000d008' as owner_mac3,
  '06460000-0000-4000-8000-00000000f001' as member_phone \gset
select pg_temp.make_mac(:'owner_id', :'host_mac', 'cwhost'), pg_temp.make_mac(:'owner_id', :'owner_mac2', 'cwowner2'),
  pg_temp.make_mac(:'admin_id', :'admin_mac', 'cwadmin'), pg_temp.make_mac(:'member_a', :'member_mac', 'cwmember'),
  pg_temp.make_mac(:'member_e', :'erase_mac', 'cwerase'), pg_temp.make_mac(:'outsider_id', :'outsider_mac', 'cwout'),
  pg_temp.make_mac(:'member_off', :'off_mac', 'cwoff'), pg_temp.make_mac(:'owner_id', :'owner_mac3', 'cwowner3');
insert into atum_private.work_phones(phone_id, owner_principal, display_name, identity_key_spki, identity_key_id,
    approval_key_spki, approval_key_id, epoch, state)
  select :'member_phone', :'member_a', 'iPhone', i, atum_private.key_id(i), a, atum_private.key_id(a), 1, 'active'
  from (select atum_private.p256_spki(pg_temp.p256_b64u('cwphone:id')) i, atum_private.p256_spki(pg_temp.p256_b64u('cwphone:ap')) a) k;

create function pg_temp.kid(p_client uuid) returns text language sql as $$
  select coalesce((select identity_key_id from atum_private.device_services where device_service_id = p_client),
    (select identity_key_id from atum_private.work_phones where phone_id = p_client))
$$;
create function pg_temp.owner_of(p_client uuid) returns uuid language sql as $$
  select coalesce((select owner_principal from atum_private.device_services where device_service_id = p_client),
    (select owner_principal from atum_private.work_phones where phone_id = p_client))
$$;
create function pg_temp.nonce() returns text language sql as $$ select md5(gen_random_uuid()::text) $$;
create function pg_temp.now_s() returns bigint language sql as $$ select floor(extract(epoch from statement_timestamp()))::bigint $$;
create function pg_temp.pem() returns text language sql immutable as $$
  select E'-----BEGIN PUBLIC KEY-----\nMCowBQYDK2VwAyEAGb9ECWmEzf6FQbrBZ9w7lshQhqowtrbLDFw4rXAxZuE=\n-----END PUBLIC KEY-----'
$$;
create function pg_temp.pem_sha() returns text language sql immutable as $$
  select encode(extensions.digest(convert_to(pg_temp.pem(), 'UTF8'), 'sha256'), 'hex')
$$;
-- A DesignateRequest as the Mac signs it. The Shell verifies the signature; SQL gets the verified key ID.
create function pg_temp.dreq(p_company uuid, p_project uuid, p_device uuid, p_home uuid, p_resume uuid default null,
  p_request uuid default gen_random_uuid(), p_env uuid default '06460000-0000-4000-8000-0000000000e1') returns jsonb
language sql as $$
  select jsonb_build_object('requestId', p_request, 'company', p_company, 'companyProject', p_project,
    'deviceServiceId', p_device,
    'enrollmentEpoch', (select enrollment_epoch from atum_private.device_services where device_service_id = p_device),
    'environmentId', p_env, 'environmentKeySha256', pg_temp.pem_sha(), 'workProjectId', 'proj_cw',
    'workspaceDigest', repeat('a', 64), 'rootDigest', repeat('b', 64), 'homeId', p_home,
    'resume', case when p_resume is null then 'null'::jsonb else jsonb_build_object('designation', p_resume) end,
    'custodyAttestation', 'dedicated_account_single_project', 'nonce', pg_temp.nonce(), 'iat', pg_temp.now_s())
$$;
create function pg_temp.designate(p_req jsonb) returns jsonb language sql as $$
  select atum.company_work_host_designate(pg_temp.owner_of((p_req->>'deviceServiceId')::uuid), p_req,
    pg_temp.kid((p_req->>'deviceServiceId')::uuid))
$$;
-- A HostOp proof under the device's identity key, at the designation's current epoch unless told otherwise.
create function pg_temp.proof(p_op text, p_device uuid, p_designation uuid, p_link bigint default 1, p_epoch bigint default null)
returns jsonb language sql as $$
  select jsonb_build_object('op', p_op, 'deviceServiceId', p_device,
    'enrollmentEpoch', (select enrollment_epoch from atum_private.device_services where device_service_id = p_device),
    'designation', jsonb_build_object('id', p_designation, 'epoch', coalesce(p_epoch,
      (select designation_epoch from atum_private.company_work_designations where id = p_designation))),
    'linkEpoch', p_link, 'bodySha256', repeat('c', 64), 'nonce', pg_temp.nonce(), 'iat', pg_temp.now_s())
$$;
create function pg_temp.sync(p_designation uuid, p_device uuid, p_link bigint default 1, p_applied bigint default 0, p_epoch bigint default null)
returns jsonb language sql as $$
  select atum.company_work_host_sync(pg_temp.owner_of(p_device), p_link, p_applied,
    pg_temp.proof('company_work_host_sync', p_device, p_designation, p_link, p_epoch), pg_temp.kid(p_device))
$$;
create function pg_temp.statement(p_designation uuid, p_link bigint default 1) returns jsonb language sql as $$
  select jsonb_build_object('deviceServiceId', d.device_service_id, 'enrollmentEpoch', d.enrollment_epoch,
    'company', d.company, 'designation', jsonb_build_object('id', d.id, 'epoch', d.designation_epoch),
    'linkEpoch', p_link, 'environmentId', d.environment_id, 'environmentKeyPem', pg_temp.pem(),
    'endpoint', 'https://cw-host.atum.example', 'doorContract', 'atum.company-work/1', 'homeId', d.home_id,
    'rootDigest', d.root_digest, 'profileDigest', repeat('d', 64), 'custodyAttestation', d.custody_attestation,
    'issuedAt', (extract(epoch from statement_timestamp()) * 1000)::bigint,
    'expiresAt', (extract(epoch from statement_timestamp()) * 1000)::bigint + 900000)
  from atum_private.company_work_designations d where d.id = p_designation
$$;
-- Statement and sync for the designated host: after this the host is reachable for mint and tickets.
create function pg_temp.host_up(p_designation uuid, p_link bigint default 1) returns text language plpgsql as $$
declare v_device uuid; r jsonb;
begin
  select device_service_id into v_device from atum_private.company_work_designations where id = p_designation;
  r := atum.company_work_statement_set(pg_temp.owner_of(v_device), pg_temp.statement(p_designation, p_link),
    repeat('s', 86), repeat('e', 85) || 'A',
    pg_temp.proof('company_work_host_statement_set', v_device, p_designation, p_link), pg_temp.kid(v_device));
  if r->>'error' is not null then return 'statement:' || (r->>'error'); end if;
  r := pg_temp.sync(p_designation, v_device, p_link);
  return coalesce('sync:' || (r->>'error'), 'up');
end $$;
-- An action payload bound to the authority the client currently sees.
create function pg_temp.action(p_kind text, p_designation uuid, p_client uuid, p_thread text default 'thread-1',
  p_action uuid default gen_random_uuid(), p_purpose text default 'identity') returns jsonb language sql as $$
  select jsonb_build_object('actionId', p_action, 'company', d.company,
      'designation', jsonb_build_object('id', d.id, 'epoch', d.designation_epoch, 'agen', d.agen),
      'host', jsonb_build_object('id', d.device_service_id, 'epoch', d.enrollment_epoch, 'link', d.link_epoch),
      'env', d.environment_id,
      'cgen', (select generation from atum_private.company_workspaces where principal = d.company),
      'inc', coalesce((select admission_epoch from atum_private.company_memberships
        where company = d.company and member = pg_temp.owner_of(p_client)), 0),
      'client', jsonb_build_object('id', p_client,
        'epoch', coalesce((select enrollment_epoch from atum_private.device_services where device_service_id = p_client),
          (select epoch from atum_private.work_phones where phone_id = p_client)),
        'keyPurpose', p_purpose, 'jkt', pg_temp.kid(p_client)),
      'thread', p_thread, 'iat', pg_temp.now_s(), 'exp', pg_temp.now_s() + 120)
    || case p_kind
      when 'Reply' then jsonb_build_object('messageId', gen_random_uuid(), 'textSha256', repeat('1', 64))
      when 'Deny' then jsonb_build_object('request', 'req-1', 'evidenceSha256', null, 'cause', 'user')
      when 'Stop' then jsonb_build_object('run', 'run-1')
      when 'AllowOnce' then jsonb_build_object('request', 'req-1', 'evidenceSha256', repeat('2', 64), 'cause', 'user')
      else jsonb_build_object('request', 'req-1', 'answersSha256', repeat('3', 64)) end
  from atum_private.company_work_designations d where d.id = p_designation
$$;
create function pg_temp.sha(p jsonb) returns text language sql as $$
  select encode(extensions.digest(convert_to(p::text, 'UTF8'), 'sha256'), 'hex')
$$;
create function pg_temp.issue_action(p_kind text, p_action jsonb) returns jsonb language sql as $$
  select atum.company_work_ticket_issue(pg_temp.owner_of((p_action#>>'{client,id}')::uuid), (p_action->>'company')::uuid,
    p_kind, p_action, pg_temp.sha(p_action), pg_temp.kid((p_action#>>'{client,id}')::uuid))
$$;
create function pg_temp.issue(p_kind text, p_designation uuid, p_client uuid, p_thread text default 'thread-1')
returns jsonb language sql as $$
  select pg_temp.issue_action(p_kind, pg_temp.action(p_kind, p_designation, p_client, p_thread))
$$;
create function pg_temp.redeem(p_ticket jsonb, p_device uuid, p_recover boolean default false, p_link bigint default 1)
returns jsonb language sql as $$
  select atum.company_work_ticket_redeem(pg_temp.owner_of(p_device), a.ticket_id, a.digest, p_recover,
    pg_temp.proof('company_work_ticket_redeem', p_device, a.designation, p_link), pg_temp.kid(p_device))
  from atum_private.company_work_actions a where a.ticket_id = (p_ticket->>'ticketId')::uuid
$$;
create function pg_temp.mint(p_actor uuid, p_designation uuid, p_client uuid) returns jsonb language sql as $$
  select atum.company_work_mint_check(p_actor, d.company, d.id, p_client,
    coalesce((select enrollment_epoch from atum_private.device_services where device_service_id = p_client),
      (select epoch from atum_private.work_phones where phone_id = p_client), 1),
    pg_temp.now_s(), pg_temp.nonce(), coalesce(pg_temp.kid(p_client), 'none'))
  from atum_private.company_work_designations d where d.id = p_designation
$$;
create function pg_temp.run_open(p_designation uuid, p_run text, p_origin jsonb, p_ceiling bigint default 100,
  p_thread text default 'thread-1') returns jsonb language sql as $$
  select atum.company_work_run_open(pg_temp.owner_of(d.device_service_id), p_thread, p_run, p_origin, p_ceiling,
    pg_temp.proof('company_work_run_open', d.device_service_id, d.id), pg_temp.kid(d.device_service_id))
  from atum_private.company_work_designations d where d.id = p_designation
$$;
create function pg_temp.run_close(p_reservation uuid, p_reason text default 'completed') returns jsonb language sql as $$
  select atum.company_work_run_close(pg_temp.owner_of(d.device_service_id), p_reservation, p_reason,
    pg_temp.proof('company_work_run_close', d.device_service_id, d.id), pg_temp.kid(d.device_service_id))
  from atum_private.company_work_runs r join atum_private.company_work_designations d on d.id = r.designation
  where r.id = p_reservation
$$;
create function pg_temp.gd(p_grant text) returns text language sql as $$
  select encode(extensions.digest(convert_to(p_grant, 'UTF8'), 'sha256'), 'hex')
$$;
create function pg_temp.claim(p_home uuid, p_designation uuid, p_transition bigint, p_kind text, p_device uuid)
returns jsonb language sql as $$
  select atum.company_work_cleanup_claim(pg_temp.owner_of(p_device),
    jsonb_build_object('homeId', p_home, 'designation', p_designation, 'transition', p_transition, 'kind', p_kind,
      'claimant', jsonb_build_object('deviceServiceId', p_device, 'enrollmentEpoch',
        (select enrollment_epoch from atum_private.device_services where device_service_id = p_device)),
      'nonce', pg_temp.nonce(), 'iat', pg_temp.now_s()), pg_temp.kid(p_device))
$$;
create function pg_temp.receipt(p_claim jsonb, p_device uuid, p_digest text default repeat('9', 64)) returns jsonb language sql as $$
  select atum.company_work_cleanup_receipt(pg_temp.owner_of(p_device),
    jsonb_build_object('claimId', p_claim->>'claimId', 'homeId', p_claim->>'homeId', 'designation', p_claim->>'designation',
      'transition', (p_claim->>'transition')::bigint, 'kind', p_claim->>'kind',
      'result', case p_claim->>'kind' when 'seal' then 'sealed' else 'erased' end, 'digest', p_digest, 'iat', pg_temp.now_s()),
    pg_temp.kid(p_device))
$$;
create function pg_temp.b1(p_device uuid) returns boolean language sql as $$
  select atum_private.work_device_company_host(p_device)
$$;

-- A Personal Work enrolment on the future host Mac, at route epoch 7 with a stored acceptance.
select atum.device_service_work_enroll(:'owner_id', jsonb_build_object('operation', 'work_enroll',
  'deviceServiceId', :'host_mac', 'socketPath', '/Users/nm/.atum/w/0123456789ab/g',
  'gateId', jsonb_build_object('deviceServiceId', :'host_mac', 'accountId', :'owner_id', 'routeEpoch', 7),
  'workGrant', jsonb_build_object('acceptedAt', (extract(epoch from clock_timestamp()) * 1000)::bigint - 5000, 'routeEpoch', 7)));
select atum.device_service_work_mac_event(:'owner_id', jsonb_build_object('operation', 'work_mac_event',
  'deviceServiceId', :'host_mac', 'accountId', :'owner_id', 'kind', 'route_opened', 'routeEpoch', 7,
  'at', (extract(epoch from clock_timestamp()) * 1000)::bigint - 4000));
insert into atum_private.device_service_work_t3_mcp(device_service_id, connect_url, sealed_credential, key_version, expires_at_ms)
  values (:'host_mac', 'https://connect.atum.example/mcp', 'v1.' || repeat('a', 16) || '.' || repeat('b', 22) || '.' || repeat('c', 32), 1,
    (extract(epoch from clock_timestamp()) * 1000)::bigint + 600000);
insert into atum_private.work_phone_classification_generations(owner_principal, device_service_id, generation)
  values (:'owner_id', :'host_mac', 1);
insert into atum_private.work_project_classifications(owner_principal, device_service_id, environment_id, project_id,
    workspace_digest, classification, basis, generation, attested_at)
  values (:'owner_id', :'host_mac', '06460000-0000-4000-8000-0000000000e9', 'proj_personal', repeat('f', 64),
    'personal', 'owner_attested', 1, clock_timestamp());
select is((select route_state || ':' || route_epoch || ':' || grant_epoch from atum_private.work_routes where device_service_id = :'host_mac'),
  'open:7:7', 'fixture: the future host Mac has an open Personal route at epoch 7 with a stored acceptance');
select is(atum.work_floor_read(:'owner_id', :'host_mac'),
  jsonb_build_object('deviceServiceId', :'host_mac', 'routeEpoch', 7, 'minimumAcceptanceEpoch', null,
    'acceptance', 'current', 'cutoffPending', false, 'companyHost', false),
  'floor read before any designation: no floor, current acceptance');

-- ── 3. The Work switch (§5.3, §7.1) ──────────────────────────────────────────────────────────────────────────────

select is(atum.company_work_read(:'owner_id', :'co')->>'workEnabled', 'false', 'no settings row is off');
select is(atum.company_work_configure(:'outsider_id', :'co', true)->>'error', 'not_member', 'an outsider cannot turn Work on');
select is(atum.company_work_configure(:'member_a', :'co', true)->>'error', 'authority_denied', 'a member cannot turn Work on');
select is(atum.company_work_configure(:'invited_id', :'co', true)->>'error', 'not_member', 'an invited member is not a member');
select is(pg_temp.designate(pg_temp.dreq(:'co', :'proj', :'host_mac', '06460000-0000-4000-8000-0000000000aa'))->>'error',
  'capability_off', 'designation is refused while the Work switch is off');
select is(atum.company_work_configure(:'admin_id', :'co', true) - 'setAt',
  jsonb_build_object('ok', true, 'companyId', :'co', 'enabled', true, 'revision', 1), 'an admin turns Work on at revision 1');
select is(atum.company_work_configure(:'owner_id', :'co', true)->>'revision', '1', 'the same value again changes nothing');
select is((select set_by from atum_private.company_work_settings where company = :'co'), :'admin_id'::uuid,
  'set_by is the authenticated actor, written by the server');
select atum.company_work_configure(:'outsider_id', :'co_b', true), atum.company_work_configure(:'outsider_id', :'co_c', true);

-- ── 4. First designation (§4.2) ──────────────────────────────────────────────────────────────────────────────────

select '06460000-0000-4000-8000-0000000000a0' as home \gset
select pg_temp.dreq(:'co', :'proj', :'host_mac', :'home') as req1 \gset
select is(atum.company_work_host_designate(:'owner_id', :'req1', pg_temp.kid(:'owner_mac2'))->>'error', 'bad_signature',
  'a request verified under another device key is refused (tampered)');
select is(atum.company_work_host_designate(:'admin_id', :'req1', pg_temp.kid(:'host_mac'))->>'error', 'device_not_registered',
  'a request naming a foreign device is refused');
select is(pg_temp.designate(pg_temp.dreq(:'co', :'proj', :'member_mac', gen_random_uuid()))->>'error', 'authority_denied',
  'a member cannot designate a host');
select is(pg_temp.designate(pg_temp.dreq(:'co', :'proj', :'off_mac', gen_random_uuid()))->>'error', 'authority_denied',
  'a member off the project cannot designate a host');
insert into atum_private.device_services(device_service_id, owner_principal, display_name, platform, os_version,
    identity_key_spki, identity_key_id, approval_key_spki, approval_key_id, matrix_user_id, matrix_device_id,
    matrix_fingerprint, enrollment_epoch, scopes, pinned_controller_keys, state)
  select '06460000-0000-4000-8000-00000000d009', :'admin_off', 'Mac off', 'macos', '15.2', i, atum_private.key_id(i), a,
    atum_private.key_id(a), '@mac_cwadminoff:atumplatform.com', 'DEV_cwadminoff', repeat('A', 43), 1, array['terminal'],
    array[repeat('K', 43)], 'active'
  from (select atum_private.p256_spki(pg_temp.p256_b64u('cwadminoff:id')) i, atum_private.p256_spki(pg_temp.p256_b64u('cwadminoff:ap')) a) k;
select is(pg_temp.designate(pg_temp.dreq(:'co', :'proj', '06460000-0000-4000-8000-00000000d009', gen_random_uuid()))->>'error',
  'no_project', 'an admin who is not on the project cannot designate a host for it');
select is(pg_temp.designate(pg_temp.dreq(:'co', :'proj', :'host_mac', :'home') || jsonb_build_object('iat', pg_temp.now_s() - 600))->>'error',
  'bad_signature', 'a stale request time is refused');
select throws_ok(format('select atum.company_work_host_designate(%L, %L, %L)', :'owner_id',
  (:'req1'::jsonb || '{"actor":"x"}')::text, pg_temp.kid(:'host_mac')), 'matrix_invalid', 'an unknown field is malformed, not ignored');

select atum.company_work_host_designate(:'owner_id', :'req1', pg_temp.kid(:'host_mac')) as des1 \gset
select is(:'des1'::jsonb - 'recordedAt' #- '{designation,id}',
  jsonb_build_object('ok', true, 'resumed', false, 'designation', jsonb_build_object('epoch', 1, 'agen', 1,
    'homeId', :'home', 'company', :'co', 'companyProject', :'proj', 'state', 'active', 'memberAuthority', 'reply')),
  'the owner designates the host: epoch 1, default member authority reply');
select :'des1'::jsonb #>> '{designation,id}' as des \gset
select is(atum.company_work_host_designate(:'owner_id', :'req1', pg_temp.kid(:'host_mac')), :'des1'::jsonb,
  'the same requestId with the same bytes returns the same result');
select is(atum.company_work_host_designate(:'owner_id', :'req1'::jsonb || jsonb_build_object('rootDigest', repeat('c', 64)),
  pg_temp.kid(:'host_mac'))->>'error', 'idempotency_conflict', 'the same requestId with different bytes conflicts');
select is((select count(*) from atum_private.company_work_designations where company = :'co'), 1::bigint, 'one designation row exists');
select is((select row(custodian, designated_by, device_service_id, enrollment_epoch) from atum_private.company_work_designations where id = :'des'),
  row(:'owner_id'::uuid, :'owner_id'::uuid, :'host_mac'::uuid, 1), 'custodian and device are taken from the authenticated caller and the verified device row');

-- Single binding: one host per project, per company, per device (P0-1).
select is(pg_temp.designate(pg_temp.dreq(:'co', :'proj2', :'owner_mac2', gen_random_uuid()))->>'error', 'resume_conflict',
  'a second project in the same company is refused (v1 cap)');
select is(pg_temp.designate(pg_temp.dreq(:'co', :'proj', :'owner_mac2', gen_random_uuid()))->>'error', 'resume_conflict',
  'a second device for the same company is refused');
select is(pg_temp.designate(pg_temp.dreq(:'co_b', :'proj_b', :'host_mac', gen_random_uuid()))->>'error', 'cleanup_required',
  'the same device for a second company is refused until its home is erased');
select is(pg_temp.designate(pg_temp.dreq(:'co', :'proj', :'admin_mac', gen_random_uuid(), :'des'))->>'error', 'resume_conflict',
  'adopting the designation with a different home_id is refused');
select throws_ok(format($$insert into atum_private.company_work_designations(home_id, company, company_project, device_service_id,
  enrollment_epoch, designation_epoch, environment_id, environment_key_sha256, work_project_id, workspace_digest, root_digest,
  custody_attestation, state) values (gen_random_uuid(), %L, %L, %L, 1, 9, gen_random_uuid(), repeat('a',64), 'p', repeat('a',64),
  repeat('a',64), 'dedicated_account_single_project', 'active')$$, :'co_b', :'proj_b', :'host_mac'), '23505', null,
  'index: one row per device in any state but erased');
select throws_ok(format($$insert into atum_private.company_work_designations(home_id, company, company_project, device_service_id,
  enrollment_epoch, designation_epoch, environment_id, environment_key_sha256, work_project_id, workspace_digest, root_digest,
  custody_attestation, state, transition) values (gen_random_uuid(), %L, %L, %L, 1, 9, gen_random_uuid(), repeat('a',64), 'p', repeat('a',64),
  repeat('a',64), 'dedicated_account_single_project', 'released', 1)$$, :'co', :'proj', :'owner_mac2'), '23505', null,
  'index: one row per company project in active, suspended or released');
select throws_ok(format($$insert into atum_private.company_work_designations(home_id, company, company_project, device_service_id,
  enrollment_epoch, designation_epoch, environment_id, environment_key_sha256, work_project_id, workspace_digest, root_digest,
  custody_attestation, state, suspend_reason, transition) values (gen_random_uuid(), %L, %L, %L, 1, 9, gen_random_uuid(), repeat('a',64), 'p',
  repeat('a',64), repeat('a',64), 'dedicated_account_single_project', 'suspended', 'work_off', 1)$$, :'co', :'proj2', :'owner_mac2'), '23505', null,
  'index: one row per company in active, suspended or released (v1 cap)');
select is((select array_agg(column_name::text order by ordinal_position) from information_schema.columns
  where table_schema = 'atum_private' and table_name = 'company_work_designation_events'),
  array['id', 'designation', 'event', 'designation_epoch', 'actor_role', 'at'],
  'designation history has no person and no device column');
select is((select array_agg(event || ':' || actor_role order by id) from atum_private.company_work_designation_events where designation = :'des'),
  array['designated:owner'], 'history records the event type and the actor role');
select throws_ok(format($$update atum_private.company_work_designations set home_id = gen_random_uuid() where id = %L$$, :'des'),
  'company_work_designation_identity_is_stable', 'the home identity of a designation cannot change');

-- ── 5. Personal exclusion on the designated device (§4.4, B1, B2, B5) ────────────────────────────────────────────

select is((select row(route_state, route_epoch, grant_epoch, grant_accepted_ms, personal_floor_epoch, personal_floor_at is not null)
  from atum_private.work_routes where device_service_id = :'host_mac'),
  row('closed'::text, 7, null::integer, null::bigint, 8, true),
  'designation closes the route, clears the acceptance, sets floor 8 and never moves route_epoch');
select is((select count(*) from atum_private.device_service_work_t3_mcp where device_service_id = :'host_mac'), 0::bigint,
  'designation deletes the T3 MCP credential');
select ok(pg_temp.b1(:'host_mac') and not pg_temp.b1(:'owner_mac2'), 'B1: the designated device is a company host, another Mac of the custodian is not');
select ok(atum_private.work_project_company_claim(:'host_mac', '06460000-0000-4000-8000-0000000000e1', 'proj_cw'),
  'B1: the bound project is a company claim');
select is((select row(classification, basis, generation > 1) from atum_private.work_project_classifications where device_service_id = :'host_mac'),
  row('restricted'::text, 'company_host'::text, true), 'B2: existing RD-7 classifications become restricted / company_host with a raised generation');
select is((select count(*) from atum_private.work_phone_company_hosts where device_service_id = :'host_mac' and company_principal = :'co'), 1::bigint,
  'B2: the RD-7 company-host record is set for the device');
select is((select count(*) from atum_private.work_phone_company_claims where device_service_id = :'host_mac' and project_id = 'proj_cw'), 1::bigint,
  'B2: the RD-7 company claim is set for the bound project');
select is(atum.work_floor_read(:'owner_id', :'host_mac'),
  jsonb_build_object('deviceServiceId', :'host_mac', 'routeEpoch', 7, 'minimumAcceptanceEpoch', 8, 'acceptance', 'none',
    'cutoffPending', false, 'companyHost', true), 'floor read on a company host: floor 8, no acceptance');
select throws_ok(format('select atum.work_floor_read(%L, %L)', :'admin_id', :'host_mac'), 'matrix_not_found', 'the floor is readable for an owned device only');

create function pg_temp.enroll(p_owner uuid, p_device uuid, p_epoch integer, p_grant_epoch integer default null) returns jsonb language sql as $$
  select atum.device_service_work_enroll(p_owner, jsonb_build_object('operation', 'work_enroll', 'deviceServiceId', p_device,
    'socketPath', '/Users/nm/.atum/w/0123456789ab/g',
    'gateId', jsonb_build_object('deviceServiceId', p_device, 'accountId', p_owner, 'routeEpoch', p_epoch))
    || case when p_grant_epoch is null then '{}'::jsonb else jsonb_build_object('workGrant',
      jsonb_build_object('acceptedAt', (extract(epoch from clock_timestamp()) * 1000)::bigint, 'routeEpoch', p_grant_epoch)) end)
$$;
create function pg_temp.mac_event(p_owner uuid, p_device uuid, p_kind text, p_epoch integer) returns jsonb language sql as $$
  select atum.device_service_work_mac_event(p_owner, jsonb_build_object('operation', 'work_mac_event', 'deviceServiceId', p_device,
    'accountId', p_owner, 'kind', p_kind, 'routeEpoch', p_epoch, 'at', (extract(epoch from clock_timestamp()) * 1000)::bigint))
$$;
create function pg_temp.carry(p_owner uuid, p_device uuid, p_epoch integer) returns jsonb language sql as $$
  select atum.device_service_work_grant_carry(p_owner, jsonb_build_object('operation', 'work_grant_carry', 'deviceServiceId', p_device,
    'gateId', jsonb_build_object('deviceServiceId', p_device, 'accountId', p_owner, 'routeEpoch', p_epoch),
    'agentPrincipal', gen_random_uuid(), 'agentGeneration', 1,
    'mintedAt', (extract(epoch from clock_timestamp()) * 1000)::bigint,
    'expiresAt', (extract(epoch from clock_timestamp()) * 1000)::bigint + 60000),
    'v1.' || repeat('a', 16) || '.' || repeat('b', 22) || '.' || repeat('c', 32), 1)
$$;
create function pg_temp.mcp_set(p_owner uuid, p_device uuid) returns jsonb language sql as $$
  select atum.device_service_work_t3_mcp_set(p_owner, p_device, 'https://connect.atum.example/mcp',
    'v1.' || repeat('a', 16) || '.' || repeat('b', 22) || '.' || repeat('c', 32), 1,
    (extract(epoch from clock_timestamp()) * 1000)::bigint + 600000)
$$;
-- Run a statement and report "message|detail|hint" of what it raised, or "ok".
create function pg_temp.raised(p_sql text) returns text language plpgsql as $$
declare v_detail text; v_hint text;
begin
  execute p_sql;
  return 'ok';
exception when others then
  get stacked diagnostics v_detail = pg_exception_detail, v_hint = pg_exception_hint;
  return sqlerrm || '|' || coalesce(v_detail, '') || '|' || coalesce(v_hint, '');
end $$;

select is(pg_temp.raised(format('select pg_temp.enroll(%L, %L, 8, 8)', :'owner_id', :'host_mac')), 'matrix_denied|company_host|',
  'enrol is refused company_host on a designated device');
select is(pg_temp.raised(format('select pg_temp.enroll(%L, %L, 7)', :'owner_id', :'host_mac')), 'matrix_denied|company_host|',
  'metadata-only enrol is refused company_host while the device is a host');
select is(pg_temp.raised(format('select pg_temp.mac_event(%L, %L, %L, 8)', :'owner_id', :'host_mac', 'route_opened')), 'matrix_denied|company_host|',
  'a delayed newer open event committed after designation is refused');
select is(pg_temp.raised(format('select pg_temp.carry(%L, %L, 7)', :'owner_id', :'host_mac')), 'matrix_denied|company_host|',
  'grant carry is refused company_host');
select is(pg_temp.raised(format('select pg_temp.mcp_set(%L, %L)', :'owner_id', :'host_mac')), 'matrix_denied|company_host|',
  'MCP set is refused company_host');
select is(pg_temp.mac_event(:'owner_id', :'host_mac', 'route_closed', 7)->>'routeState', 'closed',
  'a close event at the old epoch still works while designated');
select is(atum.device_service_work_t3_mcp_clear(:'owner_id', :'host_mac')->>'deviceServiceId', :'host_mac', 'MCP clear still works while designated');
select is((select route_epoch from atum_private.work_routes where device_service_id = :'host_mac'), 7, 'the platform never moves route_epoch');
select is(pg_temp.raised(format('select pg_temp.enroll(%L, %L, 3, 3)', :'owner_id', :'owner_mac2')), 'ok',
  'enrol on another device of the same owner is unchanged');
select is(pg_temp.raised(format('select pg_temp.mcp_set(%L, %L)', :'owner_id', :'owner_mac2')), 'ok', 'MCP set on another device is unchanged');
select is((select personal_floor_epoch from atum_private.work_routes where device_service_id = :'owner_mac2'), null, 'no floor on an undesignated device');

-- ── 6. The host's own channel: host proof, statement, sync (§4.5, §6.4) ──────────────────────────────────────────

select is(pg_temp.mint(:'member_a', :'des', :'member_mac')->>'error', 'host_unavailable', 'mint is refused until the host has stored a statement and synced');
select is(atum.company_work_host_sync(:'owner_id', 1, 0, pg_temp.proof('company_work_host_sync', :'owner_mac2', :'des'), pg_temp.kid(:'owner_mac2'))->>'error',
  'bad_host_proof', 'a second Mac of the same custodian cannot act as the host: the proof decides the device');
select is(atum.company_work_host_sync(:'owner_id', 1, 0, pg_temp.proof('company_work_host_sync', :'host_mac', :'des'), pg_temp.kid(:'owner_mac2'))->>'error',
  'bad_host_proof', 'a proof verified under another key is refused');
select is(atum.company_work_host_sync(:'admin_id', 1, 0, pg_temp.proof('company_work_host_sync', :'host_mac', :'des'), pg_temp.kid(:'host_mac'))->>'error',
  'bad_host_proof', 'another person''s bearer cannot present the host proof');
select is(atum.company_work_host_sync(:'owner_id', 1, 0, pg_temp.proof('company_work_ticket_redeem', :'host_mac', :'des'), pg_temp.kid(:'host_mac'))->>'error',
  'bad_host_proof', 'a proof for another operation is refused');
select is(atum.company_work_host_sync(:'owner_id', 1, 0, pg_temp.proof('company_work_host_sync', :'host_mac', :'des') || jsonb_build_object('iat', pg_temp.now_s() - 120),
  pg_temp.kid(:'host_mac'))->>'error', 'bad_host_proof', 'a proof older than 60 seconds is refused');
select pg_temp.proof('company_work_host_sync', :'host_mac', :'des') as replay_proof \gset
select is(atum.company_work_host_sync(:'owner_id', 1, 0, :'replay_proof', pg_temp.kid(:'host_mac'))->>'ok', 'true', 'a fresh proof is accepted');
select is(atum.company_work_host_sync(:'owner_id', 1, 0, :'replay_proof', pg_temp.kid(:'host_mac'))->>'error', 'bad_host_proof', 'a replayed host nonce is refused');
select is(atum.company_work_statement_set(:'owner_id', pg_temp.statement(:'des') || jsonb_build_object('homeId', gen_random_uuid()),
  repeat('s', 86), repeat('e', 85) || 'A', pg_temp.proof('company_work_host_statement_set', :'host_mac', :'des'), pg_temp.kid(:'host_mac'))->>'error',
  'stale_binding', 'a statement naming another home is refused');
select is(pg_temp.host_up(:'des'), 'up', 'the host stores its statement and syncs');
select is(pg_temp.sync(:'des', :'host_mac') - 'serverTime' - 'changes',
  jsonb_build_object('ok', true, 'designation', jsonb_build_object('id', :'des', 'epoch', 1, 'state', 'active', 'suspendReason', null),
    'agen', 1, 'switchRevision', 1, 'fundingState', 'available'), 'sync reports the designation, agen, switch revision and funding state');
select is(pg_temp.sync(:'des', :'host_mac', 1, 0, 5)->>'error', 'stale_binding', 'a proof ahead of the current designation epoch is refused');
select is((select count(*) from atum_private.work_routes where device_service_id = :'host_mac' and route_state = 'open'), 0::bigint,
  'the host channel needs no Work enrolment and opens no Personal route');

-- ── 7. Roles and the permission matrix (§5) ──────────────────────────────────────────────────────────────────────

select is(pg_temp.mint(:'member_a', :'des', :'member_mac') #>> '{authority}', 'reply', 'a member on the project mints with the default authority reply');
select is(pg_temp.mint(:'owner_id', :'des', :'owner_mac2') #>> '{authority}', 'approve', 'the owner on the project has approve');
select is(pg_temp.mint(:'admin_id', :'des', :'admin_mac') #>> '{authority}', 'approve', 'an admin on the project has approve');
select is(pg_temp.mint(:'member_a', :'des', :'member_phone') #>> '{client,kind}', 'ios', 'the client kind comes from the registry: a registered phone is ios');
select is(pg_temp.mint(:'member_a', :'des', :'member_mac') #>> '{client,kind}', 'desktop', 'a registered Mac is desktop');
select is(pg_temp.mint(:'admin_off', :'des', '06460000-0000-4000-8000-00000000d009')->>'error', 'no_project', 'an admin off the project has no access');
select is(pg_temp.mint(:'member_off', :'des', :'off_mac')->>'error', 'no_project', 'a member off the project has no access');
select is(pg_temp.mint(:'outsider_id', :'des', :'outsider_mac')->>'error', 'not_member', 'an outsider is not a member');
select is(pg_temp.mint(:'invited_id', :'des', :'member_mac')->>'error', 'not_member', 'an invited member is not a member');
select is(pg_temp.mint(:'susp_id', :'des', :'member_mac')->>'error', 'not_member', 'a suspended human is not admitted');
select is(pg_temp.mint(:'member_a', :'des', :'admin_mac')->>'error', 'device_not_registered', 'a member cannot mint with another person''s device');
select ok(pg_temp.mint(:'member_a', :'des', :'member_mac') ? 'sub' and not (pg_temp.mint(:'member_a', :'des', :'member_mac')::text like '%' || :'member_a' || '%'),
  'the mint answer carries the member reference and never the principal');
select is(atum_private.company_work_authority(:'co', :'des'), null, 'an organization principal has no authority');

select is(atum.company_work_read(:'member_a', :'co') - 'host',
  jsonb_build_object('ok', true, 'companyId', :'co', 'contract', 'atum.company-work/1', 'workEnabled', true, 'allowOnce', false,
    'callerRole', 'member', 'callerAuthority', 'reply', 'projectAccess', 'on_project', 'spend', null),
  'summary for a member on the project: authority reply, no spend, allowOnce false');
select is(atum.company_work_read(:'member_a', :'co') #>> '{host,projectName}', 'Work Project', 'a project member receives the host card with the project name');
select is(atum.company_work_read(:'member_off', :'co') - 'ok',
  jsonb_build_object('companyId', :'co', 'contract', 'atum.company-work/1', 'workEnabled', true, 'allowOnce', false,
    'callerRole', 'member', 'callerAuthority', null, 'projectAccess', 'none_for_you', 'spend', null, 'host', null),
  'summary for a member off the project: none for you, no host card');
select is(atum.company_work_read(:'owner_id', :'co')->'spend', jsonb_build_object('state', 'on', 'fundingEnabled', true, 'payerStopped', false),
  'the owner sees spend state');
select is(atum.company_work_read(:'outsider_id', :'co')->>'error', 'not_member', 'an outsider cannot read the summary');

select is(atum.company_work_set_authority(:'member_a', :'co', 'approve')->>'error', 'authority_denied', 'a member cannot set member_authority');
select is(atum.company_work_set_authority(:'admin_id', :'co', 'read') - 'updatedAt',
  jsonb_build_object('ok', true, 'designationId', :'des', 'designationEpoch', 1, 'agen', 2, 'memberAuthority', 'read'),
  'an admin lowers member_authority to read and agen rises');
select is(pg_temp.host_up(:'des'), 'up', 'host syncs the new fence');
select is(pg_temp.mint(:'member_a', :'des', :'member_mac') #>> '{authority}', 'read', 'the member now mints with read');
select is(pg_temp.issue('Reply', :'des', :'member_mac')->>'error', 'authority_denied', 'read cannot reply');
select is(pg_temp.issue('Deny', :'des', :'member_mac')->>'error', 'authority_denied', 'read cannot deny');
select is(pg_temp.issue('Stop', :'des', :'member_mac')->>'error', 'authority_denied', 'read cannot stop');
select is(atum.company_work_set_authority(:'owner_id', :'co', 'approve')->>'agen', '3', 'the owner raises member_authority to approve');
select is(pg_temp.issue('Reply', :'des', :'member_mac') #>> '{actor,authority}', 'approve', 'approve is stored and grants what reply grants');
select is(pg_temp.issue('AllowOnce', :'des', :'member_mac')->>'error', 'kind_not_enabled', 'AllowOnce is refused kind_not_enabled for a member with approve');
select is(pg_temp.issue('Answer', :'des', :'member_mac')->>'error', 'kind_not_enabled', 'Answer is refused kind_not_enabled');
select is(pg_temp.issue('AllowOnce', :'des', :'owner_mac2')->>'error', 'kind_not_enabled', 'AllowOnce is refused for the owner too: host only in v1');
select is(atum.company_work_ticket_issue(:'outsider_id', :'co', 'AllowOnce', null, null, null)->>'error', 'kind_not_enabled',
  'a reserved kind is refused before anything is read');
select is((select count(*) from atum_private.company_work_actions where kind not in ('Reply', 'Deny', 'Stop')), 0::bigint, 'no reserved kind is ever stored');
select is(atum.company_work_set_authority(:'owner_id', :'co', 'reply')->>'memberAuthority', 'reply', 'member_authority back to reply');
select is(pg_temp.issue('Reply', :'des', :'off_mac')->>'error', 'no_project', 'a member off the project cannot reply');
select is(pg_temp.issue('Reply', :'des', '06460000-0000-4000-8000-00000000d009')->>'error', 'no_project', 'an admin off the project cannot reply');
select is(pg_temp.issue('Reply', :'des', :'outsider_mac')->>'error', 'not_member', 'an outsider cannot reply');

-- ── 8. Tickets: issue, redeem, settle (§6.2–§6.5) ────────────────────────────────────────────────────────────────

select pg_temp.action('Reply', :'des', :'member_mac', 'thread-1') as act1 \gset
select pg_temp.issue_action('Reply', :'act1') as t1 \gset
select is(:'t1'::jsonb - 'ticketId' - 'issuedAt' - 'expiresAt' - 'stampedAt' - 'actor' - 'cgen' - 'inc' - 'client' - 'endpoint',
  jsonb_build_object('ok', true, 'actionId', :'act1'::jsonb->>'actionId', 'kind', 'Reply', 'digest', pg_temp.sha(:'act1'),
    'company', :'co', 'host', jsonb_build_object('id', :'host_mac', 'epoch', 1, 'link', 1),
    'designation', jsonb_build_object('id', :'des', 'epoch', 1, 'agen', 4), 'env', '06460000-0000-4000-8000-0000000000e1'),
  'a Reply ticket is issued with every bound generation');
select is((:'t1'::jsonb->>'expiresAt')::bigint - (:'t1'::jsonb->>'issuedAt')::bigint, 120::bigint, 'the ticket lives 120 seconds');
select is(:'t1'::jsonb->'actor', jsonb_build_object('ref', (select member_ref from atum_private.company_member_refs where company = :'co' and member = :'member_a'),
  'role', 'member', 'authority', 'reply'), 'the actor block is the member reference, role and authority taken on Platform');
select is((select row(actor, role, authority, client_kind, client_key_id, state) from atum_private.company_work_actions where ticket_id = (:'t1'::jsonb->>'ticketId')::uuid),
  row(:'member_a'::uuid, 'member'::text, 'reply'::text, 'desktop'::text, pg_temp.kid(:'member_mac'), 'issued'::text),
  'the ledger row is written from the authenticated principal, the roster and the verified key');
select is(pg_temp.issue_action('Reply', :'act1') - 'endpoint', :'t1'::jsonb - 'endpoint', 'the same bytes return the same ticket');
select is(atum.company_work_ticket_issue(:'member_a', :'co', 'Reply', :'act1'::jsonb || jsonb_build_object('textSha256', repeat('7', 64)),
  repeat('8', 64), pg_temp.kid(:'member_mac'))->>'error', 'idempotency_conflict', 'a changed body under the same actionId conflicts');
select is(pg_temp.issue_action('Reply', pg_temp.action('Reply', :'des', :'member_mac') || jsonb_build_object('iat', pg_temp.now_s() - 300, 'exp', pg_temp.now_s() - 180))->>'error',
  'bad_signature', 'a stale iat is refused');
select is(pg_temp.issue_action('Reply', jsonb_set(pg_temp.action('Reply', :'des', :'member_mac'), '{designation,agen}', '1'))->>'error',
  'stale_binding', 'an action bound to an old agen is refused');
select is(pg_temp.issue_action('Reply', jsonb_set(pg_temp.action('Reply', :'des', :'member_mac'), '{cgen}', '999'))->>'error',
  'stale_binding', 'an action bound to another workspace generation is refused');
select is(pg_temp.issue_action('Reply', pg_temp.action('Reply', :'des', :'member_mac', 'thread-1', gen_random_uuid(), 'approval'))->>'error',
  'bad_signature', 'a v1 action naming the approval key purpose is refused');
select is(atum.company_work_ticket_issue(:'member_a', :'co', 'Reply', pg_temp.action('Reply', :'des', :'member_mac'), repeat('8', 64),
  (select approval_key_id from atum_private.device_services where device_service_id = :'member_mac'))->>'error',
  'device_not_registered', 'an action verified under the approval key is not the identity key of that device');
select throws_ok(format('select atum.company_work_ticket_issue(%L, %L, %L, %L, %L, %L)', :'member_a', :'co', 'Reply',
  (pg_temp.action('Reply', :'des', :'member_mac') || '{"role":"owner"}')::text, repeat('8', 64), pg_temp.kid(:'member_mac')),
  'matrix_invalid', 'the bytes a client signs can carry no role, actor or client kind');
select is(pg_temp.issue('Deny', :'des', :'member_phone') #>> '{client,kind}', 'ios', 'a ticket from a registered phone is stamped ios');

select is(atum.company_work_ticket_redeem(:'owner_id', (:'t1'::jsonb->>'ticketId')::uuid, :'t1'::jsonb->>'digest', false,
  pg_temp.proof('company_work_ticket_redeem', :'owner_mac2', :'des'), pg_temp.kid(:'owner_mac2'))->>'error', 'bad_host_proof',
  'only the designated Mac can redeem: the custodian''s second Mac is refused');
select is(atum.company_work_ticket_redeem(:'owner_id', (:'t1'::jsonb->>'ticketId')::uuid, repeat('0', 64), false,
  pg_temp.proof('company_work_ticket_redeem', :'host_mac', :'des'), pg_temp.kid(:'host_mac'))->>'error', 'bad_signature',
  'a redemption presenting another digest is refused');
select is(pg_temp.redeem(:'t1', :'host_mac', false, 2)->>'error', 'stale_binding', 'a proof at another link epoch does not redeem');
select is((select state from atum_private.company_work_actions where ticket_id = (:'t1'::jsonb->>'ticketId')::uuid), 'refused',
  'a refused redemption is final for that ticket');
select pg_temp.issue('Reply', :'des', :'member_mac', 'thread-1') as t2 \gset
select pg_temp.redeem(:'t2', :'host_mac') as r2 \gset
select is(:'r2'::jsonb - 'redeemedAt',
  jsonb_build_object('ok', true, 'outcome', 'redeemed', 'ticketId', :'t2'::jsonb->>'ticketId', 'actionId', :'t2'::jsonb->>'actionId',
    'kind', 'Reply', 'actor', :'t2'::jsonb->'actor'), 'the designated host redeems: the commit point');
select is(pg_temp.redeem(:'t2', :'host_mac')->>'error', 'ticket_void', 'a second redemption gives no second transition');
select is(pg_temp.redeem(:'t2', :'host_mac', true)->>'outcome', 'go', 'recovery within 120 s of an uncommitted command answers go');
update atum_private.company_work_actions set redeemed_at = clock_timestamp() - interval '5 minutes' where ticket_id = (:'t2'::jsonb->>'ticketId')::uuid;
select is(pg_temp.redeem(:'t2', :'host_mac', true)->>'outcome', 'abandoned', 'recovery after 120 s abandons the ticket');
select is(pg_temp.redeem(:'t2', :'host_mac', true)->>'error', 'ticket_void', 'an abandoned ticket never dispatches again');

select pg_temp.issue('Deny', :'des', :'member_mac') as t3 \gset
select is(pg_temp.redeem(:'t3', :'host_mac')->>'outcome', 'redeemed', 'a Deny ticket redeems');
select atum.company_work_ticket_settle(:'owner_id', (:'t3'::jsonb->>'ticketId')::uuid, 'denied', '2020-01-01T00:00:00Z',
  pg_temp.proof('company_work_ticket_settle', :'host_mac', :'des'), pg_temp.kid(:'host_mac')) as s3 \gset
select is(:'s3'::jsonb - 'settledAt', jsonb_build_object('ok', true, 'ticketId', :'t3'::jsonb->>'ticketId', 'settled', true,
  'hostReportedOutcome', 'denied', 'hostReportedAt', '2020-01-01T00:00:00.000000Z'), 'the host report is stored as reported');
select ok((select settled_at > clock_timestamp() - interval '1 minute' and host_reported_at = '2020-01-01T00:00:00Z' from atum_private.company_work_actions
  where ticket_id = (:'t3'::jsonb->>'ticketId')::uuid), 'settled_at is the server clock; a host time never becomes an authoritative time');
select is(atum.company_work_ticket_settle(:'owner_id', (:'t3'::jsonb->>'ticketId')::uuid, 'failed', clock_timestamp(),
  pg_temp.proof('company_work_ticket_settle', :'host_mac', :'des'), pg_temp.kid(:'host_mac'))->>'hostReportedOutcome', 'denied',
  'a settlement retry returns the stored report');
select is(atum.company_work_ticket_settle(:'owner_id', (:'t3'::jsonb->>'ticketId')::uuid, 'denied', clock_timestamp(),
  pg_temp.proof('company_work_ticket_settle', :'owner_mac2', :'des'), pg_temp.kid(:'owner_mac2'))->>'error', 'bad_host_proof',
  'only the designated Mac can settle');

-- Expiry and the fence generation.
select pg_temp.issue('Stop', :'des', :'member_mac') as t4 \gset
update atum_private.company_work_actions set expires_at = clock_timestamp() - interval '1 second' where ticket_id = (:'t4'::jsonb->>'ticketId')::uuid;
select is(pg_temp.redeem(:'t4', :'host_mac')->>'error', 'ticket_expired', 'an expired ticket does not redeem');
select pg_temp.issue('Stop', :'des', :'member_mac') as t5 \gset
select atum.company_work_set_authority(:'owner_id', :'co', 'approve');
select is(pg_temp.redeem(:'t5', :'host_mac')->>'error', 'stale_binding', 'a ticket issued before an authority change does not redeem (agen)');
select atum.company_work_set_authority(:'owner_id', :'co', 'reply');

-- Client device revoked or rotated between issue and redeem (from the device side, step 3 to step 6).
select pg_temp.issue('Stop', :'des', :'member_mac') as t6 \gset
update atum_private.device_services set enrollment_epoch = 2 where device_service_id = :'member_mac';
select is((select state from atum_private.company_work_actions where ticket_id = (:'t6'::jsonb->>'ticketId')::uuid), 'void',
  'a client key rotation voids that client''s unredeemed tickets');
select is(pg_temp.redeem(:'t6', :'host_mac')->>'error', 'ticket_void', 'a voided ticket does not redeem');
select pg_temp.issue('Stop', :'des', :'member_phone') as t7 \gset
update atum_private.work_phones set state = 'revoked', revoked_at = clock_timestamp(), revoke_seq = revoke_seq + 1 where phone_id = :'member_phone';
select is((select state from atum_private.company_work_actions where ticket_id = (:'t7'::jsonb->>'ticketId')::uuid), 'void',
  'a phone revoke voids that phone''s unredeemed tickets');
select is(pg_temp.issue('Stop', :'des', :'member_phone')->>'error', 'device_not_registered', 'a revoked phone cannot issue');

-- Removal between issue and redeem; demote then restore (a new incarnation refuses the old ticket).
select pg_temp.issue('Reply', :'des', :'member_mac', 'thread-rejoin') as old_reply \gset
select is(pg_temp.redeem(:'old_reply', :'host_mac')->>'outcome', 'redeemed', 'a queued reply predates removal');
select pg_temp.issue('Stop', :'des', :'member_mac') as t8 \gset
select (select agen from atum_private.company_work_designations where id = :'des') as agen_before \gset
update atum_private.company_memberships set state = 'revoking' where company = :'co' and member = :'member_a';
select is((select state from atum_private.company_work_actions where ticket_id = (:'t8'::jsonb->>'ticketId')::uuid), 'void',
  'a membership entering revoking voids the member''s unredeemed tickets in the same transaction');
select ok((select agen from atum_private.company_work_designations where id = :'des') > :agen_before, 'a membership change for a person on the project raises agen');
select is(pg_temp.issue('Stop', :'des', :'member_mac')->>'error', 'not_member', 'a revoking member gets no new ticket');
select is(pg_temp.mint(:'member_a', :'des', :'member_mac')->>'error', 'not_member', 'a revoking member cannot mint');
select (select generation from atum_private.company_workspaces where principal = :'co') as cgen_before \gset
update atum_private.company_memberships set state = 'active', admission_epoch = admission_epoch + 1 where company = :'co' and member = :'member_a';
select is((select generation from atum_private.company_workspaces where principal = :'co'), :cgen_before::bigint,
  'the triggers never raise the workspace generation: existing roster answers are unchanged');
select is(pg_temp.issue_action('Stop', jsonb_set(pg_temp.action('Stop', :'des', :'member_mac'), '{inc}', '1'))->>'error', 'stale_binding',
  'after demote and restore the old incarnation is refused');
select is(pg_temp.issue('Stop', :'des', :'member_mac')->>'ok', 'true', 'the restored member issues at the new incarnation');
savepoint queue_rejoin;
select is(pg_temp.run_open(:'des', 'before-rejoin', jsonb_build_object('kind', 'ticket',
    'ticketId', :'old_reply'::jsonb->>'ticketId'), 10, 'thread-rejoin')->>'error', 'ticket_void',
  'a restored membership does not restart a reply queued under the previous admission');
rollback to savepoint queue_rejoin;
delete from atum_private.company_project_members where company = :'co' and project = :'proj' and member = :'member_a';
select is((select count(*) from atum_private.company_work_actions where actor = :'member_a' and state = 'issued'), 0::bigint,
  'removal from the project voids the member''s unredeemed tickets');
select is(pg_temp.issue('Stop', :'des', :'member_mac')->>'error', 'no_project', 'a member removed from the project gets no ticket');
insert into atum_private.company_project_members(company, project, member) values (:'co', :'proj', :'member_a');
select is(pg_temp.host_up(:'des'), 'up', 'host syncs');

-- The attribution read for project members.
select is(jsonb_array_length(atum.company_work_directory(:'admin_id', :'co', 'thread-1')->'actions') > 5, true, 'a project member reads attribution for a thread');
select ok(not (atum.company_work_directory(:'admin_id', :'co', 'thread-1')::text like '%' || :'member_a' || '%'),
  'attribution carries references, roles, kinds and times, never a principal');
select is(atum.company_work_directory(:'member_off', :'co', 'thread-1')->>'error', 'no_project', 'a member off the project cannot read attribution');

-- ── 9. Company payer: run open, grant delivery, per-call admission, settlement (§7.3) ────────────────────────────

savepoint long_run;
select lives_ok(format($$select pg_temp.run_open(%L, repeat('r', 256), '{"kind":"host_local"}')$$, :'des'),
  'a maximum-length Work run ID fits the ledger operation key');
select is((select count(*) from atum_private.company_work_runs where designation = :'des' and run = repeat('r', 256)),
  1::bigint, 'the long run reserved its hold');
rollback to savepoint long_run;

select pg_temp.issue('Reply', :'des', :'member_mac', 'thread-pay') as tp \gset
select is(pg_temp.redeem(:'tp', :'host_mac')->>'outcome', 'redeemed', 'a reply is redeemed before its run starts');
select jsonb_build_object('kind', 'ticket', 'ticketId', :'tp'::jsonb->>'ticketId') as origin1 \gset
select is(atum.company_work_run_open(:'owner_id', 'thread-pay', 'run-1', :'origin1', 100,
  pg_temp.proof('company_work_run_open', :'owner_mac2', :'des'), pg_temp.kid(:'owner_mac2'))->>'error', 'bad_host_proof',
  'only the designated Mac can open a run');
select pg_temp.run_open(:'des', 'run-1', :'origin1', 100, 'thread-pay') as ro1 \gset
select ok(:'ro1'::jsonb->>'state' = 'open' and :'ro1'::jsonb->>'grant' ~ '^[A-Za-z0-9_-]{43}$' and :'ro1'::jsonb->>'grantGeneration' = '1'
  and (:'ro1'::jsonb->>'ceilingMicroProtons')::bigint = 100, 'run open answers an open reservation with a 43-character grant at generation 1');
select is((select row(count(*), sum(amount)) from ledger.holds where principal = :'co' and state = 'open'), row(1::bigint, 100::numeric),
  'exactly one hold of the run ceiling is taken on the company ledger');
select is((select count(*) from ledger.holds where principal in (:'owner_id', :'member_a')), 0::bigint,
  'no human is held: the custodian and the replying member are never the payer');
select is((select grant_digest from atum_private.company_work_runs where id = (:'ro1'::jsonb->>'reservationId')::uuid), pg_temp.gd(:'ro1'::jsonb->>'grant'),
  'only the digest of the grant is stored');

-- A lost reply is repaired with a fresh random grant (Astra R3 P1 B): never a derived one.
select pg_temp.run_open(:'des', 'run-1', :'origin1', 100, 'thread-pay') as ro2 \gset
select ok(:'ro2'::jsonb->>'grant' ~ '^[A-Za-z0-9_-]{43}$' and :'ro2'::jsonb->>'grant' <> :'ro1'::jsonb->>'grant'
  and :'ro2'::jsonb->>'grantGeneration' = '2' and :'ro2'::jsonb->>'reservationId' = :'ro1'::jsonb->>'reservationId',
  'a replayed run open delivers a NEW grant at generation 2 for the same reservation');
select is((select row(count(*), sum(amount)) from ledger.holds where principal = :'co' and state = 'open'), row(1::bigint, 100::numeric),
  'the replay adds no hold');
select is((select count(*) from atum_private.company_work_runs where designation = :'des' and run = 'run-1'), 1::bigint, 'the replay adds no run row');
select is(atum.company_work_model_reserve(pg_temp.gd(:'ro1'::jsonb->>'grant'), 'k1', 'claude', 40), '{"state":"denied","reason":"grant_superseded"}'::jsonb,
  'the earlier grant is refused grant_superseded before any reservation');
select is(atum.company_work_model_reserve(repeat('0', 64), 'k1', 'claude', 40)->>'reason', 'grant_unknown', 'an unknown grant is refused');
select is(pg_temp.run_open(:'des', 'run-1', :'origin1', 200, 'thread-pay')->>'error', 'idempotency_conflict', 'different immutable input for the same run conflicts');
select is(pg_temp.run_open(:'des', 'run-1', '{"kind":"host_local"}', 100, 'thread-pay')->>'error', 'idempotency_conflict', 'another origin for the same run conflicts');

select is(atum.company_work_model_reserve(pg_temp.gd(:'ro2'::jsonb->>'grant'), 'k1', 'claude', 40),
  jsonb_build_object('state', 'reserved', 'reservationId', :'ro2'::jsonb->>'reservationId', 'requestKey', 'k1', 'payer', :'co',
    'ceilingMicroProtons', 40, 'remainingMicroProtons', 60), 'the first model call is admitted with the reissued grant; the payer is read from the run');
select is(atum.company_work_model_reserve(pg_temp.gd(:'ro2'::jsonb->>'grant'), 'k1', 'claude', 40)->>'remainingMicroProtons', '60', 'the same request key replays');
select is(atum.company_work_model_reserve(pg_temp.gd(:'ro2'::jsonb->>'grant'), 'k1', 'claude', 41)->>'reason', 'request_conflict', 'the same key with another ceiling conflicts');
select is(atum.company_work_model_reserve(pg_temp.gd(:'ro2'::jsonb->>'grant'), 'k-big', 'claude', 61)->>'reason', 'budget_exhausted', 'the run ceiling never grows');
select is(atum.company_work_model_charge((:'ro2'::jsonb->>'reservationId')::uuid, 'k1', 30),
  jsonb_build_object('state', 'charged', 'reservationId', :'ro2'::jsonb->>'reservationId', 'requestKey', 'k1', 'chargedMicroProtons', 30,
    'remainingMicroProtons', 70), 'a charge is recorded and frees the unused part of the call');
select is(atum.company_work_model_charge((:'ro2'::jsonb->>'reservationId')::uuid, 'k1', 30)->>'state', 'charged', 'the same charge replays');
select throws_ok(format('select atum.company_work_model_charge(%L, %L, 31)', :'ro2'::jsonb->>'reservationId', 'k1'), 'matrix_conflict', 'another amount for a charged call conflicts');
select is(atum.company_work_model_reserve(pg_temp.gd(:'ro2'::jsonb->>'grant'), 'k2', 'claude', 20)->>'state', 'reserved', 'a second call is allocated');
select is(atum.company_work_model_reserve(pg_temp.gd(:'ro2'::jsonb->>'grant'), 'k3', 'claude', 10)->>'state', 'reserved', 'a third call is allocated');

-- A run that waits hours for a decision is untouched by both generic stale jobs (Astra R2 P0 A).
update ledger.holds set created_at = now() - interval '3 hours' where principal = :'co' and state = 'open';
select ledger.release_stale_holds(interval '5 minutes', 1000), ledger.settle_stale_usage_hold(interval '5 minutes');
select is((select state from ledger.holds where id = (select hold from atum_private.company_work_runs where id = (:'ro2'::jsonb->>'reservationId')::uuid)), 'open',
  'a Work run hold three hours old survives release_stale_holds and settle_stale_usage_hold');

-- Per-call checks are re-read on every call: a host that stopped syncing serves no model call.
update atum_private.company_work_designations set last_sync_at = clock_timestamp() - interval '5 minutes' where id = :'des';
select is(atum.company_work_model_reserve(pg_temp.gd(:'ro2'::jsonb->>'grant'), 'k4', 'claude', 5)->>'reason', 'host_unavailable', 'no model call is admitted when the host sync is older than 90 s');
select is(pg_temp.mint(:'member_a', :'des', :'member_mac')->>'error', 'host_unavailable', 'no assertion is minted when the host sync is stale');
select is(pg_temp.host_up(:'des'), 'up', 'host syncs again');

-- Close: one procedure. Late usage is accepted while closing; an allocated call with no receipt costs its ceiling.
select pg_temp.run_close((:'ro2'::jsonb->>'reservationId')::uuid) as rc1 \gset
select ok(:'rc1'::jsonb->>'state' = 'closing' and :'rc1'::jsonb->>'callDeadline' is not null and :'rc1'::jsonb->'chargedMicroProtons' = 'null'::jsonb,
  'close with calls still open moves the run to closing with a call deadline');
select is(atum.company_work_model_reserve(pg_temp.gd(:'ro2'::jsonb->>'grant'), 'k5', 'claude', 5)->>'reason', 'reservation_closed', 'a closing run admits no further call');
select is(atum.company_work_model_charge((:'ro2'::jsonb->>'reservationId')::uuid, 'k2', 15)->>'state', 'charged', 'usage that arrives while the run is closing is still charged');
select is((select state from atum_private.company_work_runs where id = (:'ro2'::jsonb->>'reservationId')::uuid), 'closing', 'the run waits for its last allocated call');
select is(pg_temp.run_open(:'des', 'run-1', :'origin1', 100, 'thread-pay') - 'expiresAt' - 'reservationId',
  '{"ok":true,"ceilingMicroProtons":100,"state":"closing","grant":null,"grantGeneration":2}'::jsonb, 'a run open retry for a closing run answers the terminal state with no grant');
update atum_private.company_work_runs set call_deadline = clock_timestamp() - interval '1 second' where id = (:'ro2'::jsonb->>'reservationId')::uuid;
select is(atum.company_work_model_charge((:'ro2'::jsonb->>'reservationId')::uuid, 'k3', 4)->>'reason', 'reservation_closed',
  'a charge after the 10-minute cutoff is not applied; the charge function completes the close itself');
select is((select row(state, charged, released, (select charged from atum_private.company_work_model_calls c where c.reservation = r.id and c.request_key = 'k3'),
  (select uncertain from atum_private.company_work_model_calls c where c.reservation = r.id and c.request_key = 'k3'))
  from atum_private.company_work_runs r where r.id = (:'ro2'::jsonb->>'reservationId')::uuid),
  row('settled'::text, 55::bigint, 45::bigint, 10::bigint, true), 'the run settles once: 30 + 15 charged, the unreceipted call costs its ceiling of 10');
select is((select row(state, charged) from ledger.holds where id = (select hold from atum_private.company_work_runs where id = (:'ro2'::jsonb->>'reservationId')::uuid)),
  row('settled'::text, 55::bigint), 'the ledger hold is settled for the amount used');
select is((ledger._balances(:'co')->>'available')::bigint, (100000 - 55)::bigint, 'the company wallet paid 55 and the rest of the hold was released');
select is(pg_temp.run_close((:'ro2'::jsonb->>'reservationId')::uuid) - 'callDeadline' - 'settledAt',
  jsonb_build_object('ok', true, 'reservationId', :'ro2'::jsonb->>'reservationId', 'state', 'settled', 'chargedMicroProtons', 55, 'releasedMicroProtons', 45),
  'a close retry returns the stored result');
select is(atum.company_work_model_charge((:'ro2'::jsonb->>'reservationId')::uuid, 'k1', 30)->>'reason', 'reservation_closed', 'a charge for a settled run answers reservation_closed');
select is((select count(*) from ledger.operations where idempotency_key = 'company-work-settle:' || (:'ro2'::jsonb->>'reservationId')), 1::bigint, 'one settlement operation exists');

-- Daily pool (Astra R2 P0 B): an independent Work pool, serial per company, gating new runs only.
update atum_private.company_funding_policy set company_daily_limit_micro_protons = 250 where company = :'co';
select is(atum_private.company_work_daily_used(:'co'), 55::bigint, 'the Work pool counts the settled run at what it charged');
select pg_temp.run_open(:'des', 'run-2', '{"kind":"host_local"}', 100) as ro3 \gset
select is(:'ro3'::jsonb->>'state', 'open', 'a host-local run opens inside the daily pool');
select is(pg_temp.run_open(:'des', 'run-3', '{"kind":"host_local"}', 100)->>'error', 'daily_limit',
  'with wallet room for both and daily room for one, the second run open is refused');
update atum_private.company_funding_policy set company_daily_limit_micro_protons = 155 where company = :'co';
select ok(pg_temp.run_open(:'des', 'run-2', '{"kind":"host_local"}', 100)->>'grant' is not null, 'a replayed run open with zero remaining daily capacity still delivers a grant');
select is(atum_private.company_work_daily_used(:'co'), 155::bigint, 'the replay adds nothing to the daily sum');
select pg_temp.run_open(:'des', 'run-2', '{"kind":"host_local"}', 100) as ro3 \gset
select is(atum.company_work_model_reserve(pg_temp.gd(:'ro3'::jsonb->>'grant'), 'whole', 'claude', 100)->>'state', 'reserved',
  'the winner spends its whole reservation although the daily pool is now full');
select is(pg_temp.issue('Reply', :'des', :'member_mac')->>'error', 'daily_limit', 'at the daily limit a new reply is refused at issue');
select is(pg_temp.issue('Deny', :'des', :'member_mac')->>'ok', 'true', 'at the daily limit Deny is still allowed');
select is(pg_temp.sync(:'des', :'host_mac')->>'fundingState', 'at_limit', 'sync reports spend at limit');
select is(atum.company_work_read(:'owner_id', :'co') #>> '{spend,state}', 'daily_limit_reached', 'the owner sees the daily limit reached');
update atum_private.company_funding_policy set company_daily_limit_micro_protons = null where company = :'co';
select is(pg_temp.run_open(:'des', 'run-big', '{"kind":"host_local"}', 1001)->>'error', 'funding_unavailable', 'a ceiling above the task limit is refused');
select is(atum_private.company_work_funding_gate(:'co_b', null), 'funding_unavailable', 'an empty company wallet is unavailable whatever its members hold');

-- Funding against Work-off (§7.4).
update atum_private.company_funding_policy set enabled = false where company = :'co';
select is(pg_temp.issue('Reply', :'des', :'member_mac')->>'error', 'funding_unavailable', 'funding disabled: a new reply is refused');
select is(pg_temp.issue('Stop', :'des', :'member_mac')->>'ok', 'true', 'funding disabled: Stop is allowed');
select is(pg_temp.mint(:'member_a', :'des', :'member_mac')->>'ok', 'true', 'funding disabled: reads are allowed');
select is(pg_temp.run_open(:'des', 'run-4', '{"kind":"host_local"}', 100)->>'error', 'funding_unavailable', 'funding disabled: no run opens');
select is(atum.company_work_model_reserve(pg_temp.gd(:'ro3'::jsonb->>'grant'), 'after', 'claude', 1)->>'reason', 'funding_unavailable', 'funding disabled: the next model call of an open run is refused');
select is((select state from atum_private.company_work_runs where id = (:'ro3'::jsonb->>'reservationId')::uuid), 'closing', 'and that run closes');
update atum_private.company_funding_policy set enabled = true where company = :'co';
insert into atum_private.hermes_payer_stops(payer, reason) values (:'co', 'cw-0646');
select is(pg_temp.issue('Reply', :'des', :'member_mac')->>'error', 'payer_stopped', 'payer stopped: a new reply is refused');
select is(pg_temp.sync(:'des', :'host_mac')->>'fundingState', 'unavailable', 'payer stopped: sync reports spend unavailable');
select is(atum.company_work_read(:'owner_id', :'co') #>> '{spend,state}', 'payer_stopped', 'payer stopped: the owner sees it');
delete from atum_private.hermes_payer_stops where payer = :'co';
update atum_private.company_work_runs set call_deadline = clock_timestamp() - interval '1 second' where state = 'closing';
select is(atum.company_work_runs_sweep()->>'settled', '1', 'the scheduled sweep settles a run past its call deadline');
select is((select row(state, charged) from atum_private.company_work_runs where id = (:'ro3'::jsonb->>'reservationId')::uuid), row('settled'::text, 100::bigint),
  'its allocated call with no receipt cost the ceiling');
select pg_temp.run_open(:'des', 'run-exp', '{"kind":"host_local"}', 50) as ro4 \gset
update atum_private.company_work_runs set expires_at = clock_timestamp() - interval '1 second' where id = (:'ro4'::jsonb->>'reservationId')::uuid;
select is(atum.company_work_runs_sweep() - 'ticketsExpired', '{"closing":1,"settled":1}'::jsonb, 'a run past its 24-hour deadline closes and, with no call, settles for nothing');
select is((select row(state, charged, released) from atum_private.company_work_runs where id = (:'ro4'::jsonb->>'reservationId')::uuid), row('settled'::text, 0::bigint, 50::bigint),
  'a call that was never allocated costs nothing');
select is((ledger._balances(:'co')->>'available')::bigint, (100000 - 55 - 100)::bigint, 'ledger totals and released funds reconcile');

-- ── 10. Work off then on: the same home resumes in place (§4.2, §9.3) ────────────────────────────────────────────

select pg_temp.issue('Reply', :'des', :'member_mac', 'thread-q') as tq \gset
select pg_temp.redeem(:'tq', :'host_mac');
select pg_temp.issue('Stop', :'des', :'member_mac') as tv \gset
select pg_temp.run_open(:'des', 'run-off', '{"kind":"host_local"}', 60) as ro5 \gset
select is(atum.company_work_configure(:'owner_id', :'co', false)->>'revision', '2', 'the owner turns Work off');
select is((select row(state, suspend_reason, transition, designation_epoch) from atum_private.company_work_designations where id = :'des'),
  row('suspended'::text, 'work_off'::text, 1::bigint, 1::bigint), 'Work off suspends the host (work_off) at transition 1');
select is((select row(kind, state, device_service_id) from atum_private.company_work_cleanup_obligations where home_id = :'home' and transition = 1),
  row('seal'::text, 'pending'::text, :'host_mac'::uuid), 'a seal obligation is created for the transition');
select is((select count(*) from atum_private.company_work_statements where designation = :'des'), 0::bigint, 'the statement is deleted on suspension');
select is((select state from atum_private.company_work_actions where ticket_id = (:'tv'::jsonb->>'ticketId')::uuid), 'void', 'unredeemed tickets are voided');
select is((select state from atum_private.company_work_runs where id = (:'ro5'::jsonb->>'reservationId')::uuid), 'closing', 'open runs move to closing');
select is(pg_temp.mint(:'member_a', :'des', :'member_mac')->>'error', 'host_suspended', 'Work off: reads are refused');
select is(pg_temp.issue('Deny', :'des', :'member_mac')->>'error', 'host_suspended', 'Work off: Deny is refused');
select is(pg_temp.run_open(:'des', 'run-new', '{"kind":"host_local"}', 10)->>'error', 'host_suspended', 'Work off: no run opens');
select is(atum.company_work_model_reserve(pg_temp.gd(:'ro5'::jsonb->>'grant'), 'x', 'claude', 1)->>'reason', 'reservation_closed', 'Work off: the run grant is refused');
select is(pg_temp.sync(:'des', :'host_mac') #> '{designation}', jsonb_build_object('id', :'des', 'epoch', 1, 'state', 'suspended', 'suspendReason', 'work_off'),
  'the host learns the suspension on its signed sync');
select is(atum.company_work_cleanup_status(:'owner_id', :'home'),
  jsonb_build_object('ok', true, 'homeId', :'home', 'status', 'resumable', 'pendingTransition', 1, 'pendingKind', 'seal'), 'a home that was only sealed is resumable');
-- R4-2: the floor read depends on no company switch.
select is(atum.work_floor_read(:'owner_id', :'host_mac') - 'deviceServiceId',
  '{"routeEpoch":7,"minimumAcceptanceEpoch":8,"acceptance":"none","cutoffPending":false,"companyHost":true}'::jsonb,
  'R4-2: with company Work switched off the owner still reads the floor');
select is(atum.company_work_configure(:'owner_id', :'co', true)->>'revision', '3', 'the owner turns Work on again');
select is((select row(id, home_id, state, designation_epoch, device_service_id, custodian) from atum_private.company_work_designations where company = :'co'),
  row(:'des'::uuid, :'home'::uuid, 'active'::text, 2::bigint, :'host_mac'::uuid, :'owner_id'::uuid),
  'Work on resumes the SAME designation and home in place at a fresh authority epoch, with no request from the host');
select is((select state from atum_private.company_work_cleanup_obligations where home_id = :'home' and transition = 1 and kind = 'seal'), 'superseded',
  'the seal obligation of the earlier transition is superseded: no cleanup claim is needed to unseal');
select is(pg_temp.mint(:'member_a', :'des', :'member_mac')->>'error', 'host_unavailable', 'mint is refused until the host stores a statement for the new epoch');
select is(pg_temp.sync(:'des', :'host_mac', 1, 0, 1) #>> '{designation,epoch}', '2', 'sync at the last known epoch tells the host the current epoch');
select is(pg_temp.host_up(:'des'), 'up', 'the host stores a statement at epoch 2');
select is(pg_temp.run_open(:'des', 'run-off', '{"kind":"host_local"}', 60) - 'expiresAt' - 'reservationId',
  '{"ok":true,"ceilingMicroProtons":60,"state":"superseded","grant":null,"grantGeneration":1}'::jsonb,
  'a run open retry after Work off and on answers superseded with no grant');
select is(pg_temp.run_open(:'des', 'run-queued', jsonb_build_object('kind', 'ticket', 'ticketId', :'tq'::jsonb->>'ticketId'), 10, 'thread-q')->>'error', 'ticket_void',
  'a queued reply created under the earlier epoch is withdrawn at its start gate');
select is(jsonb_array_length(atum.company_work_directory(:'member_a', :'co', 'thread-pay')->'actions'), 1, 'history stays readable after the resume');
select atum.company_work_configure(:'owner_id', :'co', false), atum.company_work_configure(:'owner_id', :'co', true);
select is((select array_agg(transition || ':' || state order by transition) from atum_private.company_work_cleanup_obligations where home_id = :'home'),
  array['1:superseded', '2:superseded'], 'two Work-off and Work-on cycles: each seal is superseded');
select is((select designation_epoch from atum_private.company_work_designations where id = :'des'), 3::bigint, 'epochs stay monotonic');
update atum_private.company_work_runs set call_deadline = clock_timestamp() - interval '1 second' where state = 'closing';
select atum.company_work_runs_sweep();
select is(pg_temp.host_up(:'des'), 'up', 'host is up at epoch 3');

-- ── 11. Custodian loss and resume by another admin (§4.2, §9.5) ──────────────────────────────────────────────────

select (select agen from atum_private.company_work_designations where id = :'des') as agen_before \gset
update atum_private.device_services set enrollment_epoch = 2, rotated_at = clock_timestamp() where device_service_id = :'host_mac';
select is((select row(state, suspend_reason, custodian, transition) from atum_private.company_work_designations where id = :'des'),
  row('suspended'::text, 'custodian_lost'::text, :'owner_id'::uuid, 3::bigint),
  'a rotation of the host device key suspends the designation custodian_lost; nobody is assigned in the custodian''s place');
select (select agen from atum_private.company_work_designations where id = :'des') as agen_lost \gset
select ok(:agen_lost > :agen_before, 'the host device rotation raises agen');
update atum_private.device_services set enrollment_epoch = 3 where device_service_id = :'host_mac';
select is((select agen from atum_private.company_work_designations where id = :'des'), :agen_lost::bigint, 'a repeated device change changes nothing further');
select is(pg_temp.sync(:'des', :'host_mac')->>'error', 'bad_host_proof', 'the rotated host cannot present a proof for the designation');
select is(atum.company_work_configure(:'owner_id', :'co', false)->>'enabled', 'false', 'Work off while custodian_lost');
select is(atum.company_work_configure(:'owner_id', :'co', true)->>'enabled', 'true', 'Work on again');
select is((select state || ':' || suspend_reason from atum_private.company_work_designations where id = :'des'), 'suspended:custodian_lost',
  'Work on does not resume a home whose custodian was lost');
select pg_temp.claim(:'home', :'des', 3, 'seal', :'admin_mac') as stale_claim \gset
select is(:'stale_claim'::jsonb - 'claimId' - 'claimedAt',
  jsonb_build_object('ok', true, 'homeId', :'home', 'designation', :'des', 'transition', 3, 'kind', 'seal', 'eraseAuthorized', false, 'state', 'claimed'),
  'another admin claims the seal obligation with their own device');
select is(pg_temp.claim(:'home', :'des', 3, 'seal', :'admin_mac')->>'claimId', :'stale_claim'::jsonb->>'claimId', 'the same claimant, device, kind and transition get the same claim');
select is(pg_temp.claim(:'home', :'des', 3, 'seal', :'member_mac')->>'error', 'authority_denied', 'a member cannot claim cleanup');
select is(pg_temp.claim(:'home', :'des', 1, 'seal', :'admin_mac')->>'error', 'cleanup_superseded', 'a claim on a superseded transition is refused');

select is(pg_temp.designate(pg_temp.dreq(:'co', :'proj', :'admin_mac', gen_random_uuid(), :'des'))->>'error', 'resume_conflict', 'resume with another home_id is refused');
select is(pg_temp.designate(pg_temp.dreq(:'co', :'proj2', :'admin_mac', :'home', :'des'))->>'error', 'no_project', 'resume for another project is refused');
select is(pg_temp.designate(pg_temp.dreq(:'co', :'proj', :'member_mac', :'home', :'des'))->>'error', 'authority_denied', 'a member cannot resume the host');
select pg_temp.designate(pg_temp.dreq(:'co', :'proj', :'admin_mac', :'home', :'des')) as res1 \gset
select is(:'res1'::jsonb - 'recordedAt' #- '{designation,agen}',
  jsonb_build_object('ok', true, 'resumed', true, 'designation', jsonb_build_object('id', :'des', 'epoch', 4, 'homeId', :'home', 'company', :'co',
    'companyProject', :'proj', 'state', 'active', 'memberAuthority', 'reply')),
  'another admin on the project resumes the same home in place on their own device: stable id and home, fresh epoch');
select is((select row(device_service_id, custodian, enrollment_epoch) from atum_private.company_work_designations where id = :'des'),
  row(:'admin_mac'::uuid, :'admin_id'::uuid, 1), 'the device and custodian changed in place');
select is((select personal_floor_epoch from atum_private.work_routes where device_service_id = :'admin_mac'), 2, 'the resuming device gets its own Personal floor');
select is(pg_temp.receipt(:'stale_claim', :'admin_mac')->>'error', 'cleanup_superseded', 'a stale seal receipt after the resume is refused and changes nothing');
select is(pg_temp.claim(:'home', :'des', 3, 'seal', :'admin_mac')->>'error', 'cleanup_superseded', 'a stale seal claim after the resume is refused');
select ok(pg_temp.b1(:'host_mac') and pg_temp.b1(:'admin_mac'), 'B1 keeps the former device excluded while the home has unresolved custody');
select is((select count(*) from atum_private.work_phone_company_claims where device_service_id = :'host_mac'), 0::bigint,
  'after a device change only C1 remains on the former Mac, matching the absence of a bound project');
select is((select count(*) from atum_private.work_phone_company_hosts where device_service_id = :'host_mac'), 1::bigint,
  'the former Mac keeps its RD-7 device block until the home is erased');
select is(pg_temp.host_up(:'des'), 'up', 'the new custodian''s Mac is the host');
select is(pg_temp.sync(:'des', :'host_mac')->>'error', 'bad_host_proof', 'the former host Mac is refused');
savepoint demote_0646;
update atum_private.company_memberships set role = 'member' where company = :'co' and member = :'admin_id';
select is((select row(state, suspend_reason, custodian) from atum_private.company_work_designations where id = :'des'),
  row('suspended'::text, 'custodian_lost'::text, :'admin_id'::uuid), 'demoting the custodian suspends the host; nobody is assigned');
rollback to savepoint demote_0646;
savepoint owner_change_0646;
update atum_private.company_workspaces set owner = :'admin_off' where principal = :'co';
select is((select state from atum_private.company_work_designations where id = :'des'), 'active', 'an owner change that leaves the custodian an admin keeps the host');
rollback to savepoint owner_change_0646;
select is(pg_temp.issue('Stop', :'des', :'member_mac')->>'ok', 'true', 'teammates act against the resumed host');
select is(jsonb_array_length(atum.company_work_directory(:'member_a', :'co', 'thread-pay')->'actions'), 1, 'history survives the resume by another admin');

-- ── 12. Release, seal, erase: the one-way mark and R4-1 discharge (§9.3, §9.5, §20) ──────────────────────────────

select is(atum.company_work_host_erase_request(:'owner_id', :'co', :'des')->>'error', 'stale_binding', 'erase is refused for an active home: release it first');
select is(atum.company_work_host_release(:'member_a', :'co')->>'error', 'authority_denied', 'a member cannot release the host');
select is(atum.company_work_host_release(:'owner_id', :'co') - 'releasedAt',
  jsonb_build_object('ok', true, 'designationId', :'des', 'designationEpoch', 4, 'state', 'released', 'transition', 4, 'cleanupKind', 'seal'),
  'the owner releases the host: sealed at transition 4');
select is(pg_temp.mint(:'member_a', :'des', :'member_mac')->>'error', 'host_released', 'a released host serves nobody');
select pg_temp.claim(:'home', :'des', 4, 'seal', :'admin_mac') as seal_claim \gset
select is(pg_temp.receipt(:'seal_claim', :'admin_mac') - 'confirmedAt',
  jsonb_build_object('ok', true, 'claimId', :'seal_claim'::jsonb->>'claimId', 'homeId', :'home', 'designation', :'des', 'transition', 4, 'kind', 'seal',
    'result', 'sealed', 'custodyReleased', false, 'dischargedTransitions', '[]'::jsonb),
  'a seal receipt is recorded and releases nothing');
select ok(pg_temp.b1(:'host_mac') and pg_temp.b1(:'admin_mac') and (select state = 'released' from atum_private.company_work_designations where id = :'des'),
  'R4-1: a confirmed seal alone keeps B1 in place and never marks the home erased');
select is(atum.company_work_cleanup_status(:'admin_id', :'home') - 'ok', jsonb_build_object('homeId', :'home', 'status', 'resumable', 'pendingTransition', null, 'pendingKind', null),
  'a sealed home with no erase authorised is still resumable');
select is(pg_temp.claim(:'home', :'des', 4, 'erase', :'admin_mac')->>'error', 'cleanup_superseded', 'no erase claim exists before erase is authorised');
select is(atum.company_work_host_erase_request(:'member_a', :'co', :'des')->>'error', 'authority_denied', 'a member cannot request erase');
select is(atum.company_work_host_erase_request(:'admin_id', :'co', :'des') - 'eraseAuthorizedAt',
  jsonb_build_object('ok', true, 'designationId', :'des', 'designationEpoch', 4, 'state', 'released', 'eraseAuthorized', true, 'transition', 4, 'cleanupKind', 'erase'),
  'an admin authorises erase for the released home');
select is(pg_temp.designate(pg_temp.dreq(:'co', :'proj', :'admin_mac', :'home', :'des'))->>'error', 'erase_authorized', 'once erase is authorised the home can never be resumed');
select throws_ok(format('update atum_private.company_work_designations set erase_authorized_at = null where id = %L', :'des'),
  'company_work_erase_mark_is_one_way', 'the erase mark is one-way');
select throws_ok(format($$update atum_private.company_work_designations set state = 'active' where id = %L$$, :'des'), '23514', null,
  'a home with an authorised erase can never be active');
select is(atum.company_work_cleanup_status(:'admin_id', :'home') - 'ok', jsonb_build_object('homeId', :'home', 'status', 'erase_required', 'pendingTransition', 4, 'pendingKind', 'erase'),
  'status: erase required');
select is(pg_temp.claim(:'home', :'des', 4, 'seal', :'admin_mac')->>'error', 'cleanup_superseded', 'from then on a claim for that home is an erase claim');
select is(pg_temp.claim(:'home', :'des', 4, 'erase', :'member_mac')->>'error', 'authority_denied', 'a member cannot claim the erase');
select pg_temp.claim(:'home', :'des', 4, 'erase', :'owner_mac2') as erase_claim \gset
select is(:'erase_claim'::jsonb - 'claimId' - 'claimedAt',
  jsonb_build_object('ok', true, 'homeId', :'home', 'designation', :'des', 'transition', 4, 'kind', 'erase', 'eraseAuthorized', true, 'state', 'claimed'),
  'an owner claims the erase with their own device; the answer carries the erase authorisation');
select is(pg_temp.receipt(:'erase_claim', :'admin_mac')->>'error', 'authority_denied', 'a receipt from someone other than the claimant is refused');
select is(atum.company_work_cleanup_receipt(:'owner_id', jsonb_build_object('claimId', :'erase_claim'::jsonb->>'claimId', 'homeId', :'home', 'designation', :'des',
  'transition', 4, 'kind', 'erase', 'result', 'erased', 'digest', repeat('9', 64), 'iat', pg_temp.now_s()), pg_temp.kid(:'owner_mac3'))->>'error', 'bad_signature',
  'a receipt signed by a device other than the claimant''s is refused');
select is((select state from atum_private.company_work_designations where id = :'des'), 'released', 'nothing was erased by the refused receipts');
select pg_temp.receipt(:'erase_claim', :'owner_mac2') as erase_receipt \gset
select is(:'erase_receipt'::jsonb - 'confirmedAt',
  jsonb_build_object('ok', true, 'claimId', :'erase_claim'::jsonb->>'claimId', 'homeId', :'home', 'designation', :'des', 'transition', 4, 'kind', 'erase',
    'result', 'erased', 'custodyReleased', true, 'dischargedTransitions', '[1,2,3,4]'::jsonb),
  'R4-1: the confirmed erase receipt releases custody and discharges every earlier transition of the home');
select is((select row(count(*), count(*) filter (where discharged_at is not null), count(device_service_id)) from atum_private.company_work_cleanup_obligations where home_id = :'home'),
  row(5::bigint, 5::bigint, 0::bigint), 'every obligation row of the home is discharged and its device reference cleared, superseded seals included');
select is((select state from atum_private.company_work_designations where id = :'des'), 'erased', 'the home is erased');
select ok(not pg_temp.b1(:'host_mac') and not pg_temp.b1(:'admin_mac'), 'R4-1: B1 clears for every device of the erased home');
select is((select count(*) from atum_private.work_phone_company_hosts where device_service_id in (:'host_mac', :'admin_mac')), 0::bigint, 'the RD-7 company-host records are cleared');
select is((select count(*) from atum_private.work_project_classifications where device_service_id = :'host_mac'), 0::bigint, 'RD-7 needs a fresh attestation');
select is(pg_temp.receipt(:'erase_claim', :'owner_mac2') - 'confirmedAt', :'erase_receipt'::jsonb - 'confirmedAt', 'a lost acknowledgement is repaired by the same receipt');
select is(pg_temp.receipt(:'erase_claim', :'owner_mac2', repeat('8', 64))->>'error', 'idempotency_conflict', 'another receipt for the confirmed claim conflicts');
select is(atum.company_work_cleanup_status(:'admin_id', :'home')->>'status', 'none', 'status: nothing is owed');
select is((select array_agg(event order by id) from atum_private.company_work_designation_events where designation = :'des'),
  array['designated', 'authority_set', 'authority_set', 'authority_set', 'authority_set', 'authority_set', 'suspended_work_off', 'resumed',
    'suspended_work_off', 'resumed', 'suspended_custodian_lost', 'resumed', 'released', 'erase_authorized', 'erased'],
  'the surviving history has every event with its epoch, time and role');

-- ── 13. After erase: the acceptance floor, 7 → 8 (§4.4, Astra R3 P1 C) ───────────────────────────────────────────

select is(atum.work_floor_read(:'owner_id', :'host_mac') - 'deviceServiceId',
  '{"routeEpoch":7,"minimumAcceptanceEpoch":8,"acceptance":"none","cutoffPending":false,"companyHost":false}'::jsonb,
  'after erase the floor survives: minimum 8, no acceptance, not a host');
select is(pg_temp.raised(format('select pg_temp.enroll(%L, %L, 7)', :'owner_id', :'host_mac')), 'ok', 'metadata-only enrolment at 7 after erase succeeds');
select is((select row(route_state, route_epoch, grant_epoch) from atum_private.work_routes where device_service_id = :'host_mac'), row('closed'::text, 7, null::integer),
  'and reopens nothing');
select is(pg_temp.raised(format('select pg_temp.enroll(%L, %L, 8, 7)', :'owner_id', :'host_mac')), 'matrix_conflict|stale_epoch|fresh_acceptance_required:8',
  'an epoch-8 envelope carrying epoch-7 consent is refused: legacy stale_epoch bytes, the minimum in the hint');
select is(pg_temp.raised(format($$select atum.device_service_work_enroll(%L, jsonb_build_object('operation','work_enroll','deviceServiceId',%L,'socketPath','/Users/nm/.atum/w/0123456789ab/g',
  'gateId', jsonb_build_object('deviceServiceId',%L,'accountId',%L,'routeEpoch',8), 'workGrant', jsonb_build_object('acceptedAt', 1000, 'routeEpoch', 8)))$$,
  :'owner_id', :'host_mac', :'host_mac', :'owner_id')), 'matrix_conflict|stale_epoch|fresh_acceptance_required:8',
  'a consent accepted before the floor time is refused even at epoch 8');
select is(pg_temp.raised(format('select pg_temp.mac_event(%L, %L, %L, 8)', :'owner_id', :'host_mac', 'route_opened')), 'matrix_conflict|stale_epoch|fresh_acceptance_required:8',
  'an open at 8 with no stored acceptance is refused, whatever the route counter reached');
select is(pg_temp.raised(format('select pg_temp.carry(%L, %L, 8)', :'owner_id', :'host_mac')), 'matrix_denied|route_closed|fresh_acceptance_required:8',
  'a delayed grant carry after erase is refused: legacy route_closed bytes');
select is(pg_temp.raised(format('select pg_temp.mcp_set(%L, %L)', :'owner_id', :'host_mac')), 'matrix_denied|route_closed|fresh_acceptance_required:8',
  'MCP set after erase needs a stored acceptance at or above the floor');
select is(pg_temp.mac_event(:'owner_id', :'host_mac', 'route_closed', 7)->>'routeState', 'closed', 'a close at the old epoch still succeeds: the backlog drains at 7');
select is(pg_temp.raised(format('select pg_temp.enroll(%L, %L, 8, 8)', :'owner_id', :'host_mac')), 'ok', 'a fresh acceptance at epoch 8 is stored');
select is(atum.work_floor_read(:'owner_id', :'host_mac') - 'deviceServiceId',
  '{"routeEpoch":8,"minimumAcceptanceEpoch":8,"acceptance":"current","cutoffPending":false,"companyHost":false}'::jsonb,
  'the floor is satisfied and never cleared');
select is(pg_temp.mac_event(:'owner_id', :'host_mac', 'route_opened', 8)->>'routeState', 'open', 'drain at 7 then fresh acceptance at 8 reopens Personal Work');
select is(pg_temp.raised(format('select pg_temp.mcp_set(%L, %L)', :'owner_id', :'host_mac')), 'ok', 'MCP set works again');

-- ── 14. Declared loss and a replacement host (§4.2, OD-19) ───────────────────────────────────────────────────────

select '06460000-0000-4000-8000-0000000000a5' as home2, '06460000-0000-4000-8000-0000000000a6' as home3 \gset
select pg_temp.designate(pg_temp.dreq(:'co', :'proj', :'owner_mac2', :'home2')) #>> '{designation,id}' as des2 \gset
select is((select designation_epoch from atum_private.company_work_designations where id = :'des2'), 5::bigint,
  'after the confirmed erase a new home is designated; the company epoch counter stays monotonic');
select is(atum.company_work_host_abandon(:'admin_id', :'co', :'des2')->>'error', 'authority_denied', 'only the owner declares a host lost');
select is(atum.company_work_host_abandon(:'owner_id', :'co', :'des2') - 'abandonedAt',
  jsonb_build_object('ok', true, 'designationId', :'des2', 'designationEpoch', 5, 'state', 'abandoned', 'eraseAuthorized', true, 'transition', 5, 'cleanupKind', 'erase'),
  'the owner declares the host lost');
select is(pg_temp.designate(pg_temp.dreq(:'co', :'proj', :'owner_mac2', :'home2', :'des2'))->>'error', 'erase_authorized', 'an abandoned home can never be resumed');
select is(pg_temp.designate(pg_temp.dreq(:'co', :'proj', :'owner_mac2', :'home3'))->>'error', 'cleanup_required', 'the lost device stays excluded from hosting');
select pg_temp.designate(pg_temp.dreq(:'co', :'proj', :'owner_mac3', :'home3')) #>> '{designation,id}' as des3 \gset
select ok(:'des3' is not null and pg_temp.b1(:'owner_mac2'), 'a declared loss frees the project for a replacement host with a new home, and the old device stays blocked (B1)');
select is(atum.company_work_read(:'owner_id', :'co') #>> '{host,designationId}', :'des3', 'the summary shows the live host');
select throws_ok(format($$update atum_private.company_work_designations set state = 'released' where id = %L$$, :'des2'), 'company_work_final_state', 'abandoned is final');
select is(pg_temp.host_up(:'des3'), 'up', 'the replacement host is up');

-- ── 15. Member S10 (§9.4) ────────────────────────────────────────────────────────────────────────────────────────

select gen_random_uuid() as erase_phone \gset
insert into atum_private.work_phones(phone_id, owner_principal, display_name, identity_key_spki, identity_key_id,
    approval_key_spki, approval_key_id, epoch, state)
  select :'erase_phone', :'member_e', 'iPhone', i, atum_private.key_id(i), a, atum_private.key_id(a), 1, 'active'
  from (select atum_private.p256_spki(pg_temp.p256_b64u('erasephone:id')) i, atum_private.p256_spki(pg_temp.p256_b64u('erasephone:ap')) a) k;
select is(pg_temp.mint(:'member_e', :'des3', :'erase_phone')->>'ok', 'true', 'a phone mint records a nonce before S10');
select pg_temp.issue('Reply', :'des3', :'erase_mac', 'thread-s10') as te \gset
select pg_temp.redeem(:'te', :'owner_mac3');
select atum.company_work_ticket_settle(:'owner_id', (:'te'::jsonb->>'ticketId')::uuid, 'started', clock_timestamp(),
  pg_temp.proof('company_work_ticket_settle', :'owner_mac3', :'des3'), pg_temp.kid(:'owner_mac3'));
select pg_temp.issue('Stop', :'des3', :'erase_mac', 'thread-s10') as te2 \gset
select pg_temp.issue('Stop', :'des3', :'member_mac', 'thread-s10') as ta \gset
select (select member_ref from atum_private.company_member_refs where company = :'co' and member = :'member_e') as ref_e \gset
update atum_private.company_memberships set state = 'removed' where company = :'co' and member = :'member_e';
delete from atum_private.company_project_members where company = :'co' and member = :'member_e';
select is((select state from atum_private.company_work_actions where ticket_id = (:'te2'::jsonb->>'ticketId')::uuid), 'void', 'removal voids the departing member''s unredeemed ticket');

create function pg_temp.prepare_erasure_0646(p_id uuid, p_subject text, p_token text) returns uuid
language plpgsql as $$
declare req uuid := gen_random_uuid(); prep jsonb;
begin
  insert into atum_private.account_deletion_requests(id, principal, idempotency_key, body_digest, recovery_bearer_hash,
      status_token_hash, mas_subject, completes_by, apple_code_presented)
    values (req, p_id, gen_random_uuid()::text, repeat('1', 64), md5(req::text) || md5(p_id::text), p_token, p_subject,
      clock_timestamp() + interval '29 days', false);
  update atum.principals set state = 'deleting' where id = p_id;
  perform atum.account_deletion_confirm_lock(req, p_token);
  insert into atum_private.account_deletion_steps(request, system, ordinal, state)
    select req, s, o, case when s = 'principal' then 'running' else 'done' end
    from unnest(array['turns_and_cloud', 'apps_and_agents', 'drive', 'knowledge', 'storage', 'commerce', 'apple_and_google',
      'matrix', 'telemetry', 'principal']) with ordinality t(s, o);
  prep := atum_private.account_deletion_operator_prepare(req, 'ops.companywork.test');
  perform atum_private.account_deletion_operator_shutdown(req, 'ops.companywork.test', prep,
    '{"drained":true,"stopped":true,"credentialsRevoked":true,"storageFenced":true,"workspaceReconciled":true}');
  return req;
end $$;
select pg_temp.prepare_erasure_0646(:'member_e', 'CwErase0646', repeat('6', 64)) as erase_req \gset
set local session authorization account_deletion_verifier;
select atum_private.account_deletion_attest_legacy(:'erase_req', :'member_e', null, null, repeat('d', 64));
reset session authorization;
set local session authorization account_deletion_operator;
select atum_private.account_deletion_operator_legacy(:'erase_req', 'ops.companywork.test', null, null);
reset session authorization;
savepoint after_retention;
update atum_private.company_work_actions set issued_at = clock_timestamp() - interval '181 days' where actor = :'member_e';
select is(atum.company_work_retention(), 2, 'retention removes both old tickets before account deletion');
select atum_private.company_work_erase_principal(:'member_e');
select is((select count(*) from atum_private.company_work_sync_changes
  where designation = :'des3' and kind = 'member_erased' and member_ref = :'ref_e'), 1::bigint,
  'S10 still tells the host to scrub its message stamps after the last ticket aged out');
rollback to savepoint after_retention;
savepoint s10_retry_0646;
select lives_ok(format('select atum_private.account_deletion_erase_principal(%L,%L,%L)', :'erase_req', :'member_e', 'ops.companywork.test'),
  'S10: the first attempt runs the deployed 0646 hook before an injected failure');
rollback to savepoint s10_retry_0646;
select lives_ok(format('select atum_private.account_deletion_erase_principal(%L,%L,%L)', :'erase_req', :'member_e', 'ops.companywork.test'),
  'S10: the real account_deletion_erase_principal runs company_work_erase_principal cleanly on retry');
select is((select count(*) from atum_private.company_work_host_nonces where device_service_id = :'erase_phone'), 0::bigint,
  'S10 removes the phone nonce even though 0641 deletes the phone before the Company Work hook');
select is((select row(count(*), count(actor), count(actor_ref), count(client_id), count(client_key_id), bool_and(actor_erased))
  from atum_private.company_work_actions where ticket_id in ((:'te'::jsonb->>'ticketId')::uuid, (:'te2'::jsonb->>'ticketId')::uuid)),
  row(2::bigint, 0::bigint, 0::bigint, 0::bigint, 0::bigint, true), 'S10 nulls the principal, the member reference, the client ID and the key ID');
select is((select row(kind, role, authority, state, host_reported_outcome, issued_at is not null, redeemed_at is not null, settled_at is not null)
  from atum_private.company_work_actions where ticket_id = (:'te'::jsonb->>'ticketId')::uuid),
  row('Reply'::text, 'member'::text, 'reply'::text, 'redeemed'::text, 'started'::text, true, true, true), 'kind, role, authority, the three server times and the outcome are kept');
select is((select count(*) from atum_private.company_member_refs where company = :'co' and member = :'member_e' and member_ref = :'ref_e'), 1::bigint,
  'the shared company_member_refs row is untouched');
select is((select row(actor, actor_erased) from atum_private.company_work_actions where ticket_id = (:'ta'::jsonb->>'ticketId')::uuid), row(:'member_a'::uuid, false),
  'another person''s rows are untouched');
select is((select count(*) from atum_private.company_work_actions where to_jsonb(company_work_actions)::text like '%' || :'ref_e' || '%'), 0::bigint,
  'nothing joinable to the deleted member remains in the ledger');
select is((select row(kind, member_ref) from atum_private.company_work_sync_changes where designation = :'des3' and kind = 'member_erased'), row('member_erased'::text, :'ref_e'::text),
  'the host is told to drop the reference: one member_erased notice');
select md5(string_agg(to_jsonb(a)::text, '|' order by ticket_id)) as ledger_before from atum_private.company_work_actions a \gset
select (select count(*) from atum_private.company_work_sync_changes) as notices_before \gset
select atum_private.company_work_erase_principal(:'member_e');
select is((select md5(string_agg(to_jsonb(a)::text, '|' order by ticket_id)) from atum_private.company_work_actions a), :'ledger_before', 'a second erase pass changes nothing in the ledger');
select is((select count(*) from atum_private.company_work_sync_changes), :notices_before::bigint, 'a second erase pass adds no notice');
select is((atum.company_work_directory(:'member_a', :'co', 'thread-s10') #> '{actions,0}') - 'ticketId' - 'actionId' - 'issuedAt' - 'redeemedAt' - 'settledAt' - 'hostReportedAt',
  '{"kind":"Reply","actorRef":null,"actorErased":true,"role":"member","authority":"reply","clientKind":"desktop","state":"redeemed","hostReportedOutcome":"started"}'::jsonb,
  'attribution shows an erased actor with a null reference');
select pg_temp.sync(:'des3', :'owner_mac3') as sync_e \gset
select is((select jsonb_agg(c - 'seq' - 'at') from jsonb_array_elements(:'sync_e'::jsonb->'changes') c where c->>'kind' = 'member_erased'),
  jsonb_build_array(jsonb_build_object('kind', 'member_erased', 'memberRef', :'ref_e')), 'the sync carries the member_erased notice naming the reference');
select pg_temp.sync(:'des3', :'owner_mac3', 1, (select head_seq from atum_private.company_work_designations where id = :'des3'));
select is((select count(*) from atum_private.company_work_sync_changes where designation = :'des3'), 0::bigint, 'the notice is deleted on acknowledgement');
select atum_private.company_work_erase_principal(:'member_e');
select is((select count(*) from atum_private.company_work_host_refs where member_ref = :'ref_e')
  + (select count(*) from atum_private.company_work_sync_changes where member_ref = :'ref_e'), 0::bigint,
  'S10 consumes the routing pair once and does not recreate the notice after acknowledgement');

-- Custodian S10 (Astra R3 P1 F): a custodian designates, leaves a company that stays open and is deleted;
-- another admin resumes on a new device. No row names the former custodian, their device or their keys.
select (atum.matrix_resolve_principal(current_setting('cw.issuer'), 'CwCust0646')->>'principal') as cust_id \gset
select atum.matrix_human_user_record(:'cust_id', current_setting('cw.issuer'), 'CwCust0646', '@cwcust0646:atumplatform.com');
insert into atum_private.company_memberships(company, member, role, state, invited_by, accepted_at) values (:'co_b', :'cust_id', 'admin', 'active', :'outsider_id', now());
insert into atum_private.company_project_members(company, project, member) values (:'co_b', :'proj_b', :'cust_id');
select '06460000-0000-4000-8000-00000000d00a' as cust_mac, '06460000-0000-4000-8000-0000000000b5' as home_b \gset
select pg_temp.make_mac(:'cust_id', :'cust_mac', 'cwcust');
select (select identity_key_id from atum_private.device_services where device_service_id = :'cust_mac') as cust_kid \gset
select pg_temp.designate(pg_temp.dreq(:'co_b', :'proj_b', :'cust_mac', :'home_b', null, gen_random_uuid(), '06460000-0000-4000-8000-0000000000e2')) #>> '{designation,id}' as des_b \gset
select is(pg_temp.host_up(:'des_b'), 'up', 'the custodian''s host is up');
select is(pg_temp.issue('Stop', :'des_b', :'outsider_mac')->>'ok', 'true', 'a teammate acts on the departing custodian''s host');
update atum_private.company_memberships set state = 'removed' where company = :'co_b' and member = :'cust_id';
select is((select row(state, suspend_reason, custodian) from atum_private.company_work_designations where id = :'des_b'), row('suspended'::text, 'custodian_lost'::text, :'cust_id'::uuid),
  'the custodian leaving fences the host at once with nobody assigned');
delete from atum_private.company_project_members where company = :'co_b' and member = :'cust_id';
select pg_temp.prepare_erasure_0646(:'cust_id', 'CwCust0646', repeat('7', 64)) as cust_req \gset
set local session authorization account_deletion_verifier;
select atum_private.account_deletion_attest_legacy(:'cust_req', :'cust_id', null, null, repeat('d', 64));
reset session authorization;
set local session authorization account_deletion_operator;
select atum_private.account_deletion_operator_legacy(:'cust_req', 'ops.companywork.test', null, null);
reset session authorization;
select lives_ok(format('select atum_private.account_deletion_erase_principal(%L,%L,%L)', :'cust_req', :'cust_id', 'ops.companywork.test'), 'custodian S10 completes');
select is((select row(custodian, designated_by, device_service_id, state) from atum_private.company_work_designations where id = :'des_b'),
  row(null::uuid, null::uuid, null::uuid, 'suspended'::text), 'the designation keeps its history and loses the custodian and the device reference');
select is((select row(state, device_service_id) from atum_private.company_work_cleanup_obligations where home_id = :'home_b'), row('pending'::text, null::uuid),
  'the obligation stays keyed by home; its device reference is nulled when that device''s owner is deleted');
select ok(not pg_temp.b1(:'cust_mac'), 'the deleted custodian''s revoked, re-keyed device is no longer blocked');
select is(pg_temp.designate(pg_temp.dreq(:'co_b', :'proj_b', :'outsider_mac', :'home_b', :'des_b', gen_random_uuid(), '06460000-0000-4000-8000-0000000000e2')) #>> '{designation,epoch}', '2',
  'another admin resumes the home on a new device after the custodian''s S10');
select is((select count(*) from (
    select to_jsonb(t)::text x from atum_private.company_work_designations t union all
    select to_jsonb(t)::text from atum_private.company_work_designation_events t union all
    select to_jsonb(t)::text from atum_private.company_work_statements t union all
    select to_jsonb(t)::text from atum_private.company_work_cleanup_obligations t union all
    select to_jsonb(t)::text from atum_private.company_work_actions t union all
    select to_jsonb(t)::text from atum_private.company_work_requests t union all
    select to_jsonb(t)::text from atum_private.company_work_host_nonces t union all
    select to_jsonb(t)::text from atum_private.company_work_settings t) s
  where x like '%' || :'cust_id' || '%' or x like '%' || :'cust_mac' || '%' or x like '%' || :'cust_kid' || '%'), 0::bigint,
  'no row in designations, events, statements, obligations, actions, requests or nonces names the former custodian, their device or their keys');
select is((select array_agg(event || ':' || designation_epoch || ':' || actor_role order by id) from atum_private.company_work_designation_events where designation = :'des_b'),
  array['designated:1:admin', 'suspended_custodian_lost:1:system', 'resumed:2:owner'], 'event type, epoch and role remain');
select atum_private.company_work_erase_principal(:'cust_id');
select is((select designation_epoch from atum_private.company_work_designations where id = :'des_b'), 2::bigint, 'a second erase pass changes nothing');

-- ── 16. Company lifecycle: retirement, final erase, operator-authorised cleanup (§9.5, §9.6) ─────────────────────

select '06460000-0000-4000-8000-00000000d00b' as closing_mac, '06460000-0000-4000-8000-0000000000c5' as home_c \gset
select pg_temp.make_mac(:'outsider_id', :'closing_mac', 'cwclosing');
select pg_temp.designate(pg_temp.dreq(:'co_c', :'proj_c', :'closing_mac', :'home_c', null, gen_random_uuid(), '06460000-0000-4000-8000-0000000000e3')) #>> '{designation,id}' as des_c \gset
select is(pg_temp.host_up(:'des_c'), 'up', 'the closing company''s host is up');
select atum.company_work_configure(:'outsider_id', :'co_c', false);
select pg_temp.claim(:'home_c', :'des_c', 1, 'seal', :'outsider_mac') as seal_c \gset
select is(pg_temp.receipt(:'seal_c', :'outsider_mac')->>'custodyReleased', 'false', 'the closing company''s home is sealed and confirmed');
select atum.company_work_configure(:'outsider_id', :'co_c', true);
select is(pg_temp.host_up(:'des_c'), 'up', 'it resumes by the ordinary sync path with no claim');
select pg_temp.issue('Stop', :'des_c', :'outsider_mac') as tc \gset
select pg_temp.run_open(:'des_c', 'run-c', '{"kind":"host_local"}', 80) as ro_c \gset
select atum.company_work_model_reserve(pg_temp.gd(:'ro_c'::jsonb->>'grant'), 'kc', 'claude', 25);
select is(atum.company_work_erase_company(:'co', 'ops.test')->>'error', 'stale_binding', 'final erase is refused for a company that is not retired');
update atum_private.company_workspaces set retired_at = clock_timestamp() where principal = :'co_c';
select is((select row(state, suspend_reason) from atum_private.company_work_designations where id = :'des_c'), row('suspended'::text, 'company_closed'::text),
  'retirement suspends the designation (company_closed)');
select is((select state from atum_private.company_work_actions where ticket_id = (:'tc'::jsonb->>'ticketId')::uuid), 'void', 'retirement voids tickets');
select is((select state from atum_private.company_work_runs where id = (:'ro_c'::jsonb->>'reservationId')::uuid), 'closing', 'retirement moves runs to closing');
select (select agen from atum_private.company_work_designations where id = :'des_c') as agen_c \gset
update atum_private.company_workspaces set retired_at = clock_timestamp() where principal = :'co_c';
select is((select agen from atum_private.company_work_designations where id = :'des_c'), :agen_c::bigint, 'a repeated retirement changes nothing further');
select is(pg_temp.mint(:'outsider_id', :'des_c', :'outsider_mac')->>'error', 'not_member', 'a retired company serves nobody');
select is(atum.company_work_erase_company(:'co_c', 'ops.test')->>'error', 'cleanup_required', 'final erase waits until every Work run is settled');
select is(atum.company_work_model_charge((:'ro_c'::jsonb->>'reservationId')::uuid, 'kc', 20)->>'state', 'charged',
  'usage arriving after retirement is still charged, and the run settles when its last call is charged');
select is((select row(state, charged) from atum_private.company_work_runs where id = (:'ro_c'::jsonb->>'reservationId')::uuid), row('settled'::text, 20::bigint), 'the run settled for 20');
select is(atum.company_work_erase_company(:'co_c', 'ops.test') - 'runsDeleted' - 'actionsDeleted',
  jsonb_build_object('ok', true, 'company', :'co_c', 'homes', 1, 'eraseObligations', 1), 'the operator erases the company''s Work records');
select is((select count(*) from atum_private.company_work_designations where company = :'co_c') + (select count(*) from atum_private.company_work_settings where company = :'co_c')
  + (select count(*) from atum_private.company_work_actions where company = :'co_c') + (select count(*) from atum_private.company_work_runs where company = :'co_c'), 0::bigint,
  'settings, designations, events, the action ledger and run rows are gone');
select is((select array_agg(transition || ':' || kind || ':' || state order by transition, kind) from atum_private.company_work_cleanup_obligations where home_id = :'home_c'),
  array['1:seal:confirmed', '2:erase:pending', '2:seal:superseded'],
  'cleanup obligations are never deleted: the confirmed seal stays and an erase obligation is created for the home');
select is((select count(*) from pg_constraint where conrelid = 'atum_private.company_work_cleanup_obligations'::regclass and contype = 'f'), 0::bigint,
  'cleanup obligations carry no foreign key, so they outlive the company''s records');
select ok(pg_temp.b1(:'closing_mac'), 'after final company erase with an offline host, B1 still blocks the device');
select is((select count(*) from atum_private.work_phone_company_claims where device_service_id = :'closing_mac'), 0::bigint,
  'final company erase removes the RD-7 project claim while retaining the pending device block');
savepoint retired_home;
select atum.company_work_host_abandon(:'owner_id', :'co', :'des3');
select is(pg_temp.designate(pg_temp.dreq(:'co', :'proj', :'admin_mac', :'home_c'))->>'error', 'resume_conflict',
  'a retired company home with outstanding custody cannot be reused as a new home');
rollback to savepoint retired_home;
select is(atum.company_work_cleanup_status(:'outsider_id', :'home_c') - 'ok', jsonb_build_object('homeId', :'home_c', 'status', 'erase_required', 'pendingTransition', 2, 'pendingKind', 'erase'),
  'the returning Mac is told an erase is required');
select is((ledger._balances(:'co_c')->>'available')::bigint, (100000 - 20)::bigint, 'financial ledger records stay in ledger.*');
-- Retention never touches obligations; it prunes action rows 180 days after issue.
update atum_private.company_work_actions set issued_at = clock_timestamp() - interval '200 days' where ticket_id = (:'t1'::jsonb->>'ticketId')::uuid;
select (select count(*) from atum_private.company_work_cleanup_obligations) as obligations_before \gset
select is(atum.company_work_retention(), 1, 'the scheduled retention deletes action rows 180 days after issue');
select is((select count(*) from atum_private.company_work_cleanup_obligations), :obligations_before::bigint, 'retention never deletes a cleanup obligation');

-- ── 17. Host device revoke, and cleanup with no members left (§9.5) ──────────────────────────────────────────────

savepoint host_revoke_0646;
update atum_private.device_services set state = 'revoked', revoked_at = clock_timestamp(), revoke_seq = revoke_seq + 1 where device_service_id = :'owner_mac3';
select is((select row(state, suspend_reason, custodian) from atum_private.company_work_designations where id = :'des3'),
  row('suspended'::text, 'custodian_lost'::text, :'owner_id'::uuid), 'revoking the host device suspends the designation from the device side');
select is((select count(*) from atum_private.company_work_statements where designation = :'des3'), 0::bigint, 'and deletes its statement');
select is(pg_temp.mint(:'member_a', :'des3', :'member_mac')->>'error', 'host_suspended', 'and mint is refused');
rollback to savepoint host_revoke_0646;

select is(pg_temp.claim(:'home_c', :'des_c', 2, 'erase', :'member_mac')->>'error', 'authority_denied',
  'a person with no role in the closed company cannot claim its cleanup');
select is(atum.company_work_cleanup_authorize_operator(:'home_c', 2, 'seal', :'member_a', :'member_mac', 'ops.closure')->>'error', 'cleanup_superseded',
  'the operator cannot authorise a superseded seal');
savepoint operator_cleanup_0646;
select is(atum.company_work_cleanup_authorize_operator(:'home_c', 2, 'erase', :'member_a', :'member_mac', 'ops.closure')->>'ok', 'true',
  'the closure runbook authorises one named person and device');
select is(pg_temp.claim(:'home_c', :'des_c', 2, 'erase', :'off_mac')->>'error', 'authority_denied', 'nobody else is authorised by it');
select pg_temp.claim(:'home_c', :'des_c', 2, 'erase', :'member_mac') as claim_c \gset
select is(:'claim_c'::jsonb->>'state', 'claimed', 'the authorised person claims the erase after the company''s records are gone');
select is(pg_temp.receipt(:'claim_c', :'member_mac') - 'confirmedAt' - 'claimId',
  jsonb_build_object('ok', true, 'homeId', :'home_c', 'designation', :'des_c', 'transition', 2, 'kind', 'erase', 'result', 'erased',
    'custodyReleased', true, 'dischargedTransitions', '[1,2]'::jsonb),
  'only the erase receipt clears the home: the confirmed seal at transition 1 is discharged with it');
select ok(not pg_temp.b1(:'closing_mac'), 'B1 clears for the offline host once the erase is confirmed');
rollback to savepoint operator_cleanup_0646;
select ok(pg_temp.b1(:'closing_mac'), 'until then the device block outlives the company''s own records');

-- ── 18. Rollback: Unit 1 (company Work), Unit 2 (Personal floor), reapply (§10.1, R4-1, R4-2) ────────────────────

\if :{?cw_down1}
\set cw_down1_sql `cat :'cw_down1'`
\set cw_down2_sql `cat :'cw_down2'`
\set cw_up_sql `cat :'cw_up'`
-- Deferred constraint triggers of the fixture run now, so the rollbacks can drop triggers on those tables.
set constraints all immediate;

select throws_ok(:'cw_down2_sql', 'P0001', '0646 Unit 2 rollback refused: roll back Unit 1 (company Work) first',
  'Unit 2 cannot be rolled back before Unit 1');
select throws_ok(:'cw_down1_sql', 'P0001', '0646 Unit 1 rollback refused: a designation is not erased',
  'Unit 1 rollback is refused while a designation is not erased');

-- Erase every remaining home of the two open companies.
select atum.company_work_host_release(:'owner_id', :'co'), atum.company_work_host_erase_request(:'owner_id', :'co', :'des3');
select is(pg_temp.receipt(pg_temp.claim(:'home3', :'des3', 6, 'erase', :'admin_mac'), :'admin_mac')->>'custodyReleased', 'true', 'the replacement host''s home is erased');
select atum.company_work_cleanup_authorize_operator(:'home2', 5, 'erase', :'member_a', :'member_mac', 'ops.closure');
select is(pg_temp.receipt(pg_temp.claim(:'home2', :'des2', 5, 'erase', :'member_mac'), :'member_mac')->>'custodyReleased', 'true',
  'the abandoned home''s erase is confirmed by an operator-authorised claimant');
select is((select event || ':' || actor_role from atum_private.company_work_designation_events where designation = :'des2' order by id desc limit 1), 'erased:operator',
  'an operator-authorised claimant who is not an owner or admin is recorded as operator');
select is((select state from atum_private.company_work_designations where id = :'des2'), 'erased', 'an abandoned home becomes erased only by its erase receipt');
select atum.company_work_host_release(:'outsider_id', :'co_b'), atum.company_work_host_erase_request(:'outsider_id', :'co_b', :'des_b');
select is(pg_temp.receipt(pg_temp.claim(:'home_b', :'des_b', 2, 'erase', :'outsider_mac'), :'outsider_mac')->'dischargedTransitions', '[1,2]'::jsonb,
  'the resumed home''s erase discharges its superseded seal at transition 1 too');
select is((select count(*) from atum_private.company_work_designations where state <> 'erased'), 0::bigint, 'every remaining designation is erased');
select is((select count(*) from atum_private.company_work_runs where state <> 'settled'), 0::bigint, 'every Work run is settled');

-- R4-1: with every designation erased and every run settled, a home whose only confirmed receipt is a SEAL still
-- blocks Unit 1.
select throws_ok(:'cw_down1_sql', 'P0001', '0646 Unit 1 rollback refused: a home has unresolved custody (no confirmed erase receipt)',
  'R4-1: a confirmed seal alone keeps the Unit 1 rollback blocked');
select atum.company_work_cleanup_authorize_operator(:'home_c', 2, 'erase', :'member_a', :'member_mac', 'ops.closure');
select is(pg_temp.receipt(pg_temp.claim(:'home_c', :'des_c', 2, 'erase', :'member_mac'), :'member_mac')->>'custodyReleased', 'true', 'the last home''s erase is confirmed');
select is((select count(*) from atum_private.device_services d where atum_private.work_device_company_host(d.device_service_id)), 0::bigint,
  'R4-1: with every home erased, B1 is clear for every device');
savepoint unsettled_run_0646;
update atum_private.company_work_runs set state = 'closing', call_deadline = clock_timestamp(), charged = null, released = null, settle_key = null,
  settle_fingerprint = null, settle_result = null, settled_at = null where id = (:'ro4'::jsonb->>'reservationId')::uuid;
select throws_ok(:'cw_down1_sql', 'P0001', '0646 Unit 1 rollback refused: a Work run is not settled', 'Unit 1 rollback is refused while a Work run is not settled');
rollback to savepoint unsettled_run_0646;

select (select route_epoch from atum_private.work_routes where device_service_id = :'admin_mac') as admin_route_epoch \gset

-- Keep 0672 live through the Work and custody tests. Its S10 guard must come off before Unit 1.
\if :{?cw_pre_down}
select to_regclass('atum_private.company_agent_rooms_predecessors') is not null as cw_has_0672 \gset
\if :cw_has_0672
select throws_ok(:'cw_down1_sql', 'P0001',
  '0646 Unit 1 rollback refused: account_deletion_erase_principal changed after 0646; roll the later change back first',
  'Unit 1 refuses to overwrite the 0672 DM erasure guard');
\i :cw_pre_down
\endif
\endif

select lives_ok(:'cw_down1_sql', 'R4-1: Work off/on, release and erase, runs settled: the Unit 1 rollback succeeds');
select is((select count(*) from pg_class c join pg_namespace n on n.oid = c.relnamespace where n.nspname = 'atum_private' and c.relname like 'company\_work\_%'), 0::bigint,
  'Unit 1 rollback drops every company Work table');
select is((select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname in ('atum', 'atum_private')
  and (p.proname like 'company\_work\_%' or p.proname in ('work_device_company_host', 'work_project_company_claim'))), 0::bigint,
  'Unit 1 rollback drops every company Work function');
select is((select count(*) from pg_trigger where tgname like 'company\_work\_%'), 0::bigint, 'Unit 1 rollback drops every company Work trigger');
select is((select count(*) from cron.job where jobname in ('atum-company-work-runs', 'atum-company-work-retention')), 0::bigint, 'Unit 1 rollback unschedules both jobs');
select is(md5(p.prosrc), v.want, v.sig || ' is restored byte for byte by the Unit 1 rollback')
from (values ('ledger.release_stale_holds(interval,integer)', '7b4987ab7aad4bfbb82a52a4c6113d2f'),
  ('ledger.settle_stale_usage_hold(interval)', '81afd1d774c2be6afd0e178433b296d9'),
  ('atum_private.account_deletion_erase_principal(uuid,uuid,text)', '7e00a12a27c4b51413d28bd76ca7ef70')) v(sig, want)
join pg_proc p on p.oid = v.sig::regprocedure;

-- Unit 2 stays and still enforces the Personal floor without Unit 1 (R4-2).
select is((select count(*) from atum_private.work_floor_predecessors), 4::bigint, 'Unit 2 is still installed after the Unit 1 rollback');
select is(atum_private.work_facts(:'admin_mac'), null, 'the optional Work block is absent for the former company host');
select is(atum.work_floor_read(:'admin_id', :'admin_mac') - 'deviceServiceId',
  '{"routeEpoch":1,"minimumAcceptanceEpoch":2,"acceptance":"none","cutoffPending":false,"companyHost":false}'::jsonb,
  'R4-2: with company Work gone entirely the owner bearer alone still reads the enforced minimum floor');
select is(pg_temp.raised(format('select pg_temp.enroll(%L, %L, 2, 1)', :'admin_id', :'admin_mac')), 'matrix_conflict|stale_epoch|fresh_acceptance_required:2',
  'after the Unit 1 rollback the floor still refuses an old consent');
select is(pg_temp.raised(format('select pg_temp.mac_event(%L, %L, %L, 2)', :'admin_id', :'admin_mac', 'route_opened')), 'matrix_conflict|stale_epoch|fresh_acceptance_required:2',
  'and an open without a stored acceptance');
select is(pg_temp.mac_event(:'admin_id', :'admin_mac', 'route_closed', 1)->>'routeState', 'closed',
  'a close at the old epoch still uploads after the Unit 1 rollback');
select throws_ok(:'cw_down2_sql', 'P0001', '0646 Unit 2 rollback refused: a route with a floor has no stored acceptance at or above it',
  'Unit 2 rollback is refused while a floor is unsatisfied');
select is(pg_temp.raised(format('select pg_temp.enroll(%L, %L, 2, 2)', :'admin_id', :'admin_mac')), 'ok', 'R4-2: the floor read unblocks the fresh acceptance at the floor');
select is(atum.work_floor_read(:'admin_id', :'admin_mac')->>'acceptance', 'current', 'the former host now holds a current acceptance');
select count(pg_temp.enroll(d.owner_principal, d.device_service_id, w.personal_floor_epoch, w.personal_floor_epoch)) as reaccepted
from atum_private.work_routes w join atum_private.device_services d using (device_service_id)
where w.personal_floor_epoch is not null and (w.grant_epoch is null or w.grant_epoch < w.personal_floor_epoch) \gset
select is((select count(*) from atum_private.work_routes where personal_floor_epoch is not null and (grant_epoch is null or grant_epoch < personal_floor_epoch)), 0::bigint,
  'every route with a floor holds a fresh acceptance');
savepoint cutoff_pending_0646;
update atum_private.work_routes set head_seq = head_seq + 1 where device_service_id = :'admin_mac';
select throws_ok(:'cw_down2_sql', 'P0001', '0646 Unit 2 rollback refused: a route with a floor has an unacknowledged cutoff (applied_seq < head_seq)',
  'Unit 2 rollback is refused while a floored route has an unacknowledged cutoff');
rollback to savepoint cutoff_pending_0646;
select md5(string_agg(device_service_id::text || ':' || route_epoch, ',' order by device_service_id)) as route_epochs_before from atum_private.work_routes \gset
select lives_ok(:'cw_down2_sql', 'the Unit 2 rollback succeeds once every floor is satisfied');
select is((select md5(string_agg(device_service_id::text || ':' || route_epoch, ',' order by device_service_id)) from atum_private.work_routes), :'route_epochs_before',
  'the Unit 2 rollback never moves route_epoch');
select is(md5(p.prosrc), v.want, v.sig || ' is restored byte for byte by the Unit 2 rollback')
from (values ('atum.device_service_work_enroll(uuid,jsonb)', '0a353cbcc93165ad852070dd6189bd86'),
  ('atum.device_service_work_mac_event(uuid,jsonb)', '75293660d56f25da7e04a3eb02d041d5'),
  ('atum.device_service_work_grant_carry(uuid,jsonb,text,integer)', '796bce1362169c8b5e9c011f60e312f9'),
  ('atum.device_service_work_t3_mcp_set(uuid,uuid,text,text,integer,bigint)', '459ecff1b51d8a0b65ed5102e7a7b1d1')) v(sig, want)
join pg_proc p on p.oid = v.sig::regprocedure;
select is((select count(*) from information_schema.columns where table_schema = 'atum_private' and table_name = 'work_routes'
  and column_name in ('personal_floor_epoch', 'personal_floor_at')), 0::bigint, 'the Unit 2 rollback drops the two floor columns');
select ok(to_regprocedure('atum.work_floor_read(uuid,uuid)') is null and to_regprocedure('atum_private.work_floor_guard(uuid,text,integer,bigint)') is null
  and to_regclass('atum_private.work_floor_predecessors') is null, 'the Unit 2 rollback drops the floor read, the guard and its predecessor store');

-- Clean reapply.
select lives_ok(:'cw_up_sql', '0646 reapplies cleanly after both rollbacks');
select is((select count(*) from pg_class c join pg_namespace n on n.oid = c.relnamespace where n.nspname = 'atum_private' and c.relkind = 'r' and c.relname like 'company\_work\_%'),
  13::bigint, 'the reapply recreates the thirteen company Work tables');
select is((select count(*) from cron.job where jobname in ('atum-company-work-runs', 'atum-company-work-retention')), 2::bigint, 'the reapply registers both jobs');
select is((select count(*) from atum_private.work_floor_predecessors) + (select count(*) from atum_private.company_work_predecessors), 7::bigint,
  'the reapply stores all seven predecessors again');
select ok(position('work_floor_guard' in pg_get_functiondef('atum.device_service_work_enroll(uuid,jsonb)'::regprocedure)) > 0
  and position('company_work_runs' in pg_get_functiondef('ledger.release_stale_holds(interval,integer)'::regprocedure)) > 0
  and position('company_work_erase_principal' in pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure)) > 0,
  'the reapply restores every guarded replace');
\else
select pass('rollback section skipped: run through scripts/run-model-policy-pgtap.sh to exercise both rollback units');
\endif

select * from finish();
rollback;
