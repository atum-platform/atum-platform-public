-- 0680: Additive single-RPC hot-path wrappers for app connection states batch
-- and the final 6 direct-auth Matrix route families (Platform Batch 5D).
\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(95);

-- ── 1. Function metadata, SECURITY DEFINER, pinned search_path, volatility, and ACLs (58) ───
create temp table rpc(signature text, expected_vol "char");
insert into rpc values
  ('atum.matrix_app_connection_states_batch(uuid,uuid[])', 'v'),
  ('atum.matrix_contacts_admitted(text,text,text,uuid,bigint,text,text,text,text,jsonb,text)', 'v'),
  ('atum.company_people_roles_admitted(text,text,text,uuid,text,bigint,jsonb)', 'v'),
  ('atum.company_bot_fleet_admitted(text,text,text,uuid,uuid,uuid,uuid,bigint,jsonb)', 'v'),
  ('atum.company_board_wave_a_admitted(text,text,text,uuid,uuid,jsonb)', 'v'),
  ('atum.company_base_mac_admitted(text,text,text,uuid,bigint,integer)', 'v'),
  ('atum.chat_memory_list_admitted(text,text)', 'v');

select ok(
  (select prosecdef
     and proconfig = array['search_path=pg_catalog, pg_temp']
     and provolatile = rpc.expected_vol
   from pg_proc where oid = rpc.signature::regprocedure),
  rpc.signature || ' is SECURITY DEFINER with pinned search_path and expected volatility'
) from rpc order by rpc.signature;

select ok(
  not has_function_privilege(r, rpc.signature, 'EXECUTE'),
  r || ' cannot execute ' || rpc.signature
) from rpc, unnest(array['public', 'anon', 'authenticated', 'ledger_service', 'atum_drive_ingress', 'atum_ratelimit_preparer']) r
order by rpc.signature, r;

select ok(
  has_function_privilege('service_role', rpc.signature, 'EXECUTE'),
  'service_role can execute ' || rpc.signature
) from rpc order by rpc.signature;

select pg_has_role(session_user, 'anon', 'SET') as can_set_anon,
       pg_has_role(session_user, 'authenticated', 'SET') as can_set_authenticated \gset

\if :can_set_anon
set local role anon;
select throws_ok(
  $$select atum.matrix_app_connection_states_batch(gen_random_uuid(), array[gen_random_uuid()])$$,
  '42501', null, 'anon execution of matrix_app_connection_states_batch is rejected'
);
reset role;
\else
select ok(not has_function_privilege('anon', 'atum.matrix_app_connection_states_batch(uuid,uuid[])', 'EXECUTE'), 'anon denied (ACL)');
\endif

\if :can_set_authenticated
set local role authenticated;
select throws_ok(
  $$select atum.matrix_contacts_admitted('https://auth.atumplatform.com/', 'Auth0680', 'list')$$,
  '42501', null, 'authenticated execution of matrix_contacts_admitted is rejected'
);
reset role;
\else
select ok(not has_function_privilege('authenticated', 'atum.matrix_contacts_admitted(text,text,text,uuid,bigint,text,text,text,text,jsonb,text)', 'EXECUTE'), 'authenticated denied (ACL)');
\endif

-- ── Fixture setup ────────────────────────────────────────────────────────────────────────────
\set issuer 'https://auth.atumplatform.com/'
\set sub_a '01J0680XSERA00000000000001'
\set sub_b '01J0680XSERB00000000000002'
\set sub_susp '01J0680SXSP000000000000003'

select atum.matrix_resolve_principal(:'issuer', :'sub_a')->>'principal' as owner_a,
       atum.matrix_resolve_principal(:'issuer', :'sub_b')->>'principal' as owner_b,
       atum.matrix_resolve_principal(:'issuer', :'sub_susp')->>'principal' as owner_susp \gset

select atum.matrix_human_user_record((:'owner_a')::uuid, :'issuer', :'sub_a', '@usera0680:atumplatform.com');
select atum.matrix_human_user_record((:'owner_b')::uuid, :'issuer', :'sub_b', '@userb0680:atumplatform.com');
select atum.matrix_human_user_record((:'owner_susp')::uuid, :'issuer', :'sub_susp', '@susp0680:atumplatform.com');
update atum.principals set state = 'suspended' where id = (:'owner_susp')::uuid;

-- Two apps for matrix_app_connection_states_batch parity: app_1 active/eligible, app_2 disabled.
select
  '06800000-0000-4000-8000-000000000010'::uuid as app_1,
  '06800000-0000-4000-8000-000000000011'::uuid as app_1_ver,
  '06800000-0000-4000-8000-000000000020'::uuid as app_2
\gset

insert into atum.apps(id, slug, display_name, verification_tier) values
  ((:'app_1')::uuid, 'batch-app-one-0680', 'Batch App One 0680', 'verified'),
  ((:'app_2')::uuid, 'batch-app-two-0680', 'Batch App Two 0680', 'unverified');
insert into atum.app_versions(id, app_id, version, runtime_kind, protocol_version, config_digest, status, conformance_status, conformance_evidence_digest)
  values ((:'app_1_ver')::uuid, (:'app_1')::uuid, '1.0.0', 'remote', 2, repeat('a', 64), 'approved', 'passed', repeat('b', 64));
update atum.apps
  set active_version_id = (:'app_1_ver')::uuid, status = 'active', launch_policy = 'linked_only', connection_required = true
  where id = (:'app_1')::uuid;
select atum.configure_app_launch_eligibility((:'app_1')::uuid, true, 'pgtap 0680', false);

-- Company workspace fixture for company_{people_roles,bot_fleet,board_wave_a,base_mac}_admitted.
with org as (insert into atum.principals(kind) values ('organization') returning id)
select id::text as co_1 from org \gset

insert into atum_private.company_workspaces(principal, issuer, display_name, owner, created_by)
  values ((:'co_1')::uuid, :'issuer', 'Co One 0680', (:'owner_a')::uuid, (:'owner_a')::uuid);
insert into atum_private.company_memberships(company, member, role, state, invited_by, accepted_at) values
  ((:'co_1')::uuid, (:'owner_a')::uuid, 'admin', 'active', (:'owner_a')::uuid, now()),
  ((:'co_1')::uuid, (:'owner_b')::uuid, 'member', 'active', (:'owner_a')::uuid, now());
-- The roster joins company_member_refs for the viewer as well as the edited member.
select atum_private.company_member_ref(:'co_1', :'owner_a') as ref_a,
       atum_private.company_member_ref(:'co_1', :'owner_b') as ref_b \gset

-- ── 2. atum.matrix_app_connection_states_batch(...) (7) ─────────────────────────────────────
select throws_ok(
  format('select atum.matrix_app_connection_states_batch(null, array[%L::uuid])', :'app_1'),
  '22023', 'matrix_invalid', 'matrix_app_connection_states_batch rejects null target_principal'
);
select throws_ok(
  format('select atum.matrix_app_connection_states_batch(%L::uuid, null)', :'owner_a'),
  '22023', 'matrix_invalid', 'matrix_app_connection_states_batch rejects null target_app_ids'
);
select throws_ok(
  format('select atum.matrix_app_connection_states_batch(%L::uuid, (select array_agg(gen_random_uuid()) from generate_series(1, 101)))', :'owner_a'),
  '22023', 'matrix_invalid', 'matrix_app_connection_states_batch rejects > 100 unique app IDs'
);
select is(
  atum.matrix_app_connection_states_batch((:'owner_a')::uuid, '{}'::uuid[]),
  '{}'::jsonb,
  'matrix_app_connection_states_batch returns empty object for empty array'
);
select is(
  atum.matrix_app_connection_states_batch((:'owner_a')::uuid, array[null::uuid, null::uuid]),
  '{}'::jsonb,
  'matrix_app_connection_states_batch returns empty object for all-null array'
);
select is(
  atum.matrix_app_connection_states_batch((:'owner_a')::uuid, array[(:'app_2')::uuid, (:'app_1')::uuid, (:'app_1')::uuid]),
  jsonb_build_object(
    :'app_1', atum.matrix_app_connection_state((:'owner_a')::uuid, (:'app_1')::uuid),
    :'app_2', atum.matrix_app_connection_state((:'owner_a')::uuid, (:'app_2')::uuid)
  ),
  'matrix_app_connection_states_batch deduplicates and matches matrix_app_connection_state verbatim'
);
select is(
  atum.matrix_app_connection_states_batch((:'owner_susp')::uuid, array[(:'app_1')::uuid]),
  jsonb_build_object(
    :'app_1', atum.matrix_app_connection_state((:'owner_susp')::uuid, (:'app_1')::uuid)
  ),
  'matrix_app_connection_states_batch matches matrix_app_connection_state verbatim for suspended principal'
);

-- ── 3. atum.matrix_contacts_admitted(...) (7) ───────────────────────────────────────────────
select throws_ok(
  format('select atum.matrix_contacts_admitted(%L, %L, %L)', :'issuer', :'sub_a', 'bogus'),
  '22023', 'matrix_invalid', 'matrix_contacts_admitted rejects unknown operation'
);
select throws_ok(
  format('select atum.matrix_contacts_admitted(%L, %L, %L)', :'issuer', :'sub_susp', 'list'),
  'P0001', 'matrix_denied', 'matrix_contacts_admitted rejects suspended principal'
);
select is(
  atum.matrix_contacts_admitted(:'issuer', :'sub_a', 'list'),
  atum.contact_list((:'owner_a')::uuid),
  'matrix_contacts_admitted list matches contact_list verbatim'
);
select atum.matrix_contacts_admitted(
  :'issuer', :'sub_a', 'save', null, 0, '@userb0680:atumplatform.com', 'Binh 0680', 'friend', 'Note 0680', null, 'desktop'
) as saved_contact \gset
select is(
  (:'saved_contact'::jsonb)->>'outcome',
  'ok',
  'matrix_contacts_admitted save creates contact'
);
select (:'saved_contact'::jsonb)#>>'{contact,contactId}' as contact_1 \gset
select is(
  atum.matrix_contacts_admitted(:'issuer', :'sub_a', 'read', (:'contact_1')::uuid),
  atum.contact_read((:'owner_a')::uuid, (:'contact_1')::uuid),
  'matrix_contacts_admitted read matches contact_read verbatim'
);
select is(
  atum.matrix_contacts_admitted(
    :'issuer', :'sub_a', 'update', (:'contact_1')::uuid, 1, null, null, null, null, '{"alias":"Binh Updated"}'::jsonb, 'desktop'
  )#>>'{contact,alias}',
  'Binh Updated',
  'matrix_contacts_admitted update updates contact alias'
);
select is(
  (atum.matrix_contacts_admitted(
    :'issuer', :'sub_a', 'remove', (:'contact_1')::uuid, 2
  )->>'removed')::boolean,
  true,
  'matrix_contacts_admitted remove deletes contact'
);

-- ── 4. atum.company_people_roles_admitted(...) (4) ──────────────────────────────────────────
select throws_ok(
  format('select atum.company_people_roles_admitted(%L, %L, %L, %L::uuid)', :'issuer', :'sub_a', 'bogus', :'co_1'),
  '22023', 'matrix_invalid', 'company_people_roles_admitted rejects unknown operation'
);
select throws_ok(
  format('select atum.company_people_roles_admitted(%L, %L, %L, %L::uuid)', :'issuer', :'sub_susp', 'read', :'co_1'),
  'P0001', 'matrix_denied', 'company_people_roles_admitted rejects suspended principal'
);
select is(
  atum.company_people_roles_admitted(:'issuer', :'sub_a', 'read', (:'co_1')::uuid),
  atum.company_people_roles_read((:'owner_a')::uuid, (:'co_1')::uuid),
  'company_people_roles_admitted read matches company_people_roles_read verbatim'
);
select is(
  atum.company_people_roles_admitted(
    :'issuer', :'sub_a', 'write', (:'co_1')::uuid, :'ref_b', 0, '{"title":"Staff Engineer"}'::jsonb
  )->>'outcome',
  'ok',
  'company_people_roles_admitted write updates member description'
);

-- ── 5. atum.company_bot_fleet_admitted(...) (4) ─────────────────────────────────────────────
select throws_ok(
  format('select atum.company_bot_fleet_admitted(%L, %L, %L, %L::uuid)', :'issuer', :'sub_a', 'bogus', :'co_1'),
  '22023', 'matrix_invalid', 'company_bot_fleet_admitted rejects unknown operation'
);
select throws_ok(
  format('select atum.company_bot_fleet_admitted(%L, %L, %L, %L::uuid)', :'issuer', :'sub_susp', 'company_bot_list', :'co_1'),
  'P0001', 'matrix_denied', 'company_bot_fleet_admitted rejects suspended principal'
);
select is(
  atum.company_bot_fleet_admitted(:'issuer', :'sub_a', 'company_bot_list', (:'co_1')::uuid),
  atum.company_bot_list((:'owner_a')::uuid, (:'co_1')::uuid),
  'company_bot_fleet_admitted list matches company_bot_list verbatim'
);
select is(
  atum.company_bot_fleet_admitted(:'issuer', :'sub_a', 'company_bot_ensure_default_cos', (:'co_1')::uuid)->>'id',
  atum.company_bot_ensure_default_cos((:'owner_a')::uuid, (:'co_1')::uuid)->>'id',
  'company_bot_fleet_admitted ensure_default_cos matches company_bot_ensure_default_cos verbatim'
);

-- ── 6. atum.company_board_wave_a_admitted(...) (4) ──────────────────────────────────────────
select throws_ok(
  format('select atum.company_board_wave_a_admitted(%L, %L, %L, %L::uuid)', :'issuer', :'sub_a', 'bogus', :'co_1'),
  '22023', 'matrix_invalid', 'company_board_wave_a_admitted rejects unknown method'
);
select throws_ok(
  format('select atum.company_board_wave_a_admitted(%L, %L, %L, %L::uuid)', :'issuer', :'sub_susp', 'read', :'co_1'),
  'P0001', 'matrix_denied', 'company_board_wave_a_admitted rejects suspended principal'
);
select is(
  atum.company_board_wave_a_admitted(:'issuer', :'sub_a', 'read', (:'co_1')::uuid, null, '{}'::jsonb),
  atum.company_board_wave_a_read((:'owner_a')::uuid, (:'co_1')::uuid, '{}'::jsonb),
  'company_board_wave_a_admitted read matches company_board_wave_a_read verbatim'
);
select is(
  atum.company_board_wave_a_admitted(:'issuer', :'sub_a', 'views', (:'co_1')::uuid, null, '{"operation":"list"}'::jsonb),
  atum.company_board_wave_a_views((:'owner_a')::uuid, (:'co_1')::uuid, '{"operation":"list"}'::jsonb),
  'company_board_wave_a_admitted views matches company_board_wave_a_views verbatim'
);

-- ── 7. atum.company_base_mac_admitted(...) (5) ──────────────────────────────────────────────
select throws_ok(
  format('select atum.company_base_mac_admitted(%L, %L, %L, %L::uuid)', :'issuer', :'sub_a', 'bogus', :'co_1'),
  '22023', 'matrix_invalid', 'company_base_mac_admitted rejects unknown operation'
);
select is(
  atum.company_base_mac_admitted(:'issuer', :'sub_susp', 'status', (:'co_1')::uuid),
  jsonb_build_object('ok', false, 'error', 'authority_denied'),
  'company_base_mac_admitted maps suspended principal to authority_denied'
);
select is(
  atum.company_base_mac_admitted(:'issuer', :'sub_a', 'status', null),
  jsonb_build_object('ok', false, 'error', 'authority_denied'),
  'company_base_mac_admitted maps null companyId to authority_denied'
);
select is(
  atum.company_base_mac_admitted(:'issuer', :'sub_a', 'status', (:'co_1')::uuid),
  atum.company_base_mac_status((:'owner_a')::uuid, (:'co_1')::uuid, 300),
  'company_base_mac_admitted status matches company_base_mac_status verbatim'
);
select is(
  atum.company_base_mac_admitted(:'issuer', :'sub_a', 'clear', (:'co_1')::uuid, null),
  atum.company_base_mac_clear((:'owner_a')::uuid, (:'co_1')::uuid, null),
  'company_base_mac_admitted clear matches company_base_mac_clear verbatim'
);

-- ── 8. atum.chat_memory_list_admitted(...) (3) ──────────────────────────────────────────────
select throws_ok(
  format('select atum.chat_memory_list_admitted(%L, %L)', '', :'sub_a'),
  '22023', 'chat_memory_invalid', 'chat_memory_list_admitted maps invalid issuer to chat_memory_invalid (22023)'
);
select throws_ok(
  format('select atum.chat_memory_list_admitted(%L, %L)', :'issuer', :'sub_susp'),
  '42501', 'chat_memory_denied', 'chat_memory_list_admitted maps suspended principal to chat_memory_denied (42501)'
);
select is(
  atum.chat_memory_list_admitted(:'issuer', :'sub_a'),
  jsonb_build_object(
    'ownerPrincipal', (:'owner_a')::uuid,
    'result', atum.chat_memory_list((:'owner_a')::uuid)
  ),
  'chat_memory_list_admitted matches ownerPrincipal + chat_memory_list verbatim'
);

-- ── 9. Rollback and re-apply cleanliness (3) ────────────────────────────────────────────────
savepoint sp_0680_rollback;
\if :{?batch5d_down}
\i :batch5d_down
\else
drop function if exists atum.chat_memory_list_admitted(text, text);
drop function if exists atum.company_base_mac_admitted(text, text, text, uuid, bigint, integer);
drop function if exists atum.company_board_wave_a_admitted(text, text, text, uuid, uuid, jsonb);
drop function if exists atum.company_bot_fleet_admitted(text, text, text, uuid, uuid, uuid, uuid, bigint, jsonb);
drop function if exists atum.company_people_roles_admitted(text, text, text, uuid, text, bigint, jsonb);
drop function if exists atum.matrix_contacts_admitted(text, text, text, uuid, bigint, text, text, text, text, jsonb, text);
drop function if exists atum.matrix_app_connection_states_batch(uuid, uuid[]);
\endif
select is(
  (select count(*) from rpc where to_regprocedure(signature) is not null),
  0::bigint,
  '0680 rollback removes all 7 functions cleanly'
);
\if :{?batch5d_up}
\i :batch5d_up
\else
rollback to savepoint sp_0680_rollback;
\endif
select is(
  (select count(*) from rpc where to_regprocedure(signature) is not null),
  7::bigint,
  '0680 re-apply restores all 7 functions cleanly'
);
select is(
  atum.matrix_app_connection_states_batch((:'owner_a')::uuid, array[(:'app_1')::uuid])->(:'app_1'),
  atum.matrix_app_connection_state((:'owner_a')::uuid, (:'app_1')::uuid),
  're-applied matrix_app_connection_states_batch retains exact parity'
);

select * from finish();
rollback;
