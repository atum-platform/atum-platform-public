-- 0648 pgTAP acceptance suite: REQ-TEAMSPACE-SLACK-UX-NAMED-BOT-01 Wave 1a (P1-platform).
-- Self-contained: all fixtures and writes roll back.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();

-- ── 1. RLS, table privileges & service-only RPC security boundary ──────────────────────
select ok(c.relrowsecurity and not exists (
  select 1 from aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) a where a.grantee <> c.relowner
), c.relname || ' enforces RLS with owner-only direct privileges')
from pg_class c
where c.oid in ('atum_private.company_bot_profiles'::regclass, 'atum_private.company_bot_profile_requests'::regclass);

select ok(p.prosecdef and p.proconfig @> array['search_path=pg_catalog, pg_temp']
  and (select array_agg(a.grantee order by a.grantee)
       from aclexplode(p.proacl) a where a.grantee <> p.proowner) = array['service_role'::regrole::oid],
  p.proname || ' is SECURITY DEFINER with pinned search_path and service_role-only EXECUTE')
from pg_proc p
where p.pronamespace = 'atum'::regnamespace
  and p.proname in (
    'company_bot_profile_read', 'company_bot_profile_write',
    'company_bot_handle_check', 'company_bot_handle', 'alias_operator_hold_company',
    'company_workspace_create_v12', 'company_bot_definition_read',
    'company_bot_profile_reconcile_work', 'company_bot_profile_reconcile_plan',
    'company_bot_profile_reconcile_complete'
  );

select ok(not has_function_privilege('service_role', p.oid, 'EXECUTE'),
  p.proname || ' helper stays private')
from pg_proc p
where p.pronamespace = 'atum_private'::regnamespace
  and p.proname in (
    'company_bot_release_request', 'company_bot_name_accept', 'company_bot_default_name',
    'company_bot_homeserver', 'company_bot_avatar_accept', 'company_bot_release_pending_holds',
    'company_bot_assign_held_handle', 'company_bot_profile_on_create', 'company_bot_profile_on_retire'
  );

-- ── 2. Fixtures: actors, two companies, controller, alias policy approval ──────────────
create temp table fx(k text primary key, v text not null);
create function pg_temp.u(k text) returns uuid language sql as $$ select v::uuid from pg_temp.fx where fx.k = $1 $$;

-- Approve alias policy v1 inside this rollback-only transaction.
select atum.alias_policy_approve('ops-0648', 1);

do $$
declare
  v_issuer text := 'https://p1-0648.invalid/' || gen_random_uuid()::text;
  v_hs text := 'matrix.p1-0648.invalid';
  v_owner uuid;
  v_owner2 uuid;
  v_admin uuid;
  v_member uuid;
  v_other_owner uuid;
  v_company uuid;
  v_other_company uuid;
  v_prebind_company uuid;
  v_retire_company uuid;
  v_long_company uuid;
  v_custom80_company uuid;
  v_controller uuid := gen_random_uuid();
  v_digest text := repeat(replace(gen_random_uuid()::text, '-', ''), 2);
  v_agent uuid;
  v_executor uuid;
  v_other_agent uuid;
  v_other_executor uuid;
  v_prebind_agent uuid;
  v_prebind_executor uuid;
  v_inc uuid;
  v_priv_exec uuid;
  v_priv_agent uuid;
begin
  v_owner := (atum.matrix_resolve_principal(v_issuer, 'owner0648')->>'principal')::uuid;
  v_owner2 := (atum.matrix_resolve_principal(v_issuer, 'owner20648')->>'principal')::uuid;
  v_admin := (atum.matrix_resolve_principal(v_issuer, 'admin0648')->>'principal')::uuid;
  v_member := (atum.matrix_resolve_principal(v_issuer, 'member0648')->>'principal')::uuid;
  v_other_owner := (atum.matrix_resolve_principal(v_issuer, 'otherowner0648')->>'principal')::uuid;

  perform atum.matrix_human_user_record(v_owner, v_issuer, 'owner0648', '@owner0648:' || v_hs);
  perform atum.matrix_human_user_record(v_owner2, v_issuer, 'owner20648', '@owner20648:' || v_hs);
  perform atum.matrix_human_user_record(v_admin, v_issuer, 'admin0648', '@admin0648:' || v_hs);
  perform atum.matrix_human_user_record(v_member, v_issuer, 'member0648', '@member0648:' || v_hs);
  perform atum.matrix_human_user_record(v_other_owner, v_issuer, 'otherowner0648', '@otherowner0648:' || v_hs);

  insert into atum_private.cloud_controllers(id) values (v_controller);
  insert into atum_private.cloud_controller_credentials(controller, digest) values (v_controller, v_digest);

  -- Primary company (SKINEXA, vi locale) — provisioned with shared agent + private CoS pair.
  insert into atum.principals(kind) values ('organization') returning id into v_company;
  insert into atum_private.company_workspaces(principal, issuer, display_name, created_by, owner, onboarding_locale)
    values (v_company, v_issuer, 'SKINEXA', v_owner, v_owner, 'vi');
  insert into atum_private.company_memberships(company, member, role, state, invited_by, accepted_at, admission_epoch) values
    (v_company, v_owner, 'admin', 'active', v_owner, clock_timestamp(), 1),
    (v_company, v_owner2, 'admin', 'active', v_owner, clock_timestamp(), 1),
    (v_company, v_admin, 'admin', 'active', v_owner, clock_timestamp(), 1),
    (v_company, v_member, 'member', 'active', v_owner, clock_timestamp(), 1);
  perform atum.company_ai_ensure(v_company);
  perform atum.company_ai_assignment_work(v_controller, v_digest, null);
  select agent, executor into v_agent, v_executor from atum_private.company_ai_identity_jobs where company = v_company;
  perform atum.company_ai_identity_bound(v_controller, v_digest, v_company, v_agent, v_executor,
    v_issuer, 'MAS0648MAIN', '@agent-06480000000000000001:' || v_hs);
  update atum_private.company_ai_agents set state = 'ready' where company = v_company;

  -- A member may open the first private DM after the shared profile was synced.
  perform atum.company_bot_profile_reconcile_complete(v_controller, v_digest, v_company, 1, array[v_agent]);
  -- Bind one private CoS pair for v_member in v_company.
  perform atum.company_private_cos_ensure(v_member, v_company,
    jsonb_build_object('schemaVersion', 1, 'requestId', gen_random_uuid(), 'action', 'ensure', 'trigger', 'dm_open'));
  select membership_incarnation into v_inc from atum_private.company_private_cos_pairs
    where company = v_company and member = v_member and state in ('uncreated', 'preparing', 'ready');
  perform atum.company_private_cos_work(v_controller, v_digest, null);
  select executor, agent into v_priv_exec, v_priv_agent
    from atum_private.company_private_cos_identity_jobs where membership_incarnation = v_inc;
  perform atum.company_private_cos_identity_provisioned(v_controller, v_digest, v_priv_exec, jsonb_build_object(
    'schemaVersion', 1, 'membershipIncarnation', v_inc,
    'issuer', v_issuer, 'masUser', 'MAS0648PRIV', 'matrixUser', '@agent-06480000000000000002:' || v_hs));
  delete from atum_private.company_channel_manager;
  perform atum.company_channel_manager_assign(v_controller, v_digest, v_issuer, 'MAS0648MGR', '@mgr0648:' || v_hs);
  update atum_private.company_channel_manager
    set session_state = 'active', trust = 'active', session_id = 'MGRSESS0648', session_expires = clock_timestamp() + interval '1 hour';
  perform atum.company_private_cos_identity_bound(v_controller, v_digest, v_priv_exec, jsonb_build_object(
    'schemaVersion', 1, 'membershipIncarnation', v_inc,
    'issuer', v_issuer, 'masUser', 'MAS0648PRIV', 'matrixUser', '@agent-06480000000000000002:' || v_hs,
    'roomId', '!priv0648:' || v_hs, 'profileDigest', repeat('b', 64)));
  update atum_private.company_private_cos_pairs set state = 'ready' where membership_incarnation = v_inc;

  -- Second company (different owner, also provisioned for same-revision isolation & cross-company negative tests).
  insert into atum.principals(kind) values ('organization') returning id into v_other_company;
  insert into atum_private.company_workspaces(principal, issuer, display_name, created_by, owner, onboarding_locale)
    values (v_other_company, v_issuer, 'Beta Labs', v_other_owner, v_other_owner, 'en');
  insert into atum_private.company_memberships(company, member, role, state, invited_by, accepted_at, admission_epoch)
    values (v_other_company, v_other_owner, 'admin', 'active', v_other_owner, clock_timestamp(), 1);
  perform atum.company_ai_ensure(v_other_company);
  perform atum.company_ai_assignment_work(v_controller, v_digest, null);
  select agent, executor into v_other_agent, v_other_executor from atum_private.company_ai_identity_jobs where company = v_other_company;
  perform atum.company_ai_identity_bound(v_controller, v_digest, v_other_company, v_other_agent, v_other_executor,
    v_issuer, 'MAS0648OTHER', '@agent-06480000000000000003:' || v_hs);
  update atum_private.company_ai_agents set state = 'ready' where company = v_other_company;

  -- Pre-binding company (no company_ai_agents row yet) for single pending hold + bind + reconcile test.
  insert into atum.principals(kind) values ('organization') returning id into v_prebind_company;
  insert into atum_private.company_workspaces(principal, issuer, display_name, created_by, owner, onboarding_locale)
    values (v_prebind_company, v_issuer, 'Prebind Co', v_owner, v_owner, 'en');
  insert into atum_private.company_memberships(company, member, role, state, invited_by, accepted_at, admission_epoch)
    values (v_prebind_company, v_owner, 'admin', 'active', v_owner, clock_timestamp(), 1);
  perform atum.company_ai_ensure(v_prebind_company);
  perform atum.company_ai_assignment_work(v_controller, v_digest, null);
  select agent, executor into v_prebind_agent, v_prebind_executor from atum_private.company_ai_identity_jobs where company = v_prebind_company;

  -- Retiring company (for retirement pending-hold release test).
  insert into atum.principals(kind) values ('organization') returning id into v_retire_company;
  insert into atum_private.company_workspaces(principal, issuer, display_name, created_by, owner, onboarding_locale)
    values (v_retire_company, v_issuer, 'Retire Co', v_owner, v_owner, 'en');
  insert into atum_private.company_memberships(company, member, role, state, invited_by, accepted_at, admission_epoch)
    values (v_retire_company, v_owner, 'admin', 'active', v_owner, clock_timestamp(), 1);

  -- 120-character company name + 124-char legacy company_ai_agents.display_name fixture.
  insert into atum.principals(kind) values ('organization') returning id into v_long_company;
  insert into atum_private.company_workspaces(principal, issuer, display_name, created_by, owner, onboarding_locale)
    values (v_long_company, v_issuer, repeat('界', 120), v_owner, v_owner, 'en');
  insert into atum_private.company_memberships(company, member, role, state, invited_by, accepted_at, admission_epoch)
    values (v_long_company, v_owner, 'admin', 'active', v_owner, clock_timestamp(), 1);
  perform atum.company_ai_ensure(v_long_company);
  perform atum.company_ai_assignment_work(v_controller, v_digest, null);
  perform atum.company_ai_identity_bound(v_controller, v_digest, j.company, j.agent, j.executor,
    v_issuer, 'MAS0648LONG', '@agent-06480000000000000004:' || v_hs)
    from atum_private.company_ai_identity_jobs j where j.company = v_long_company;
  -- Simulate pre-0648 124-char legacy default stored on company_ai_agents while canonical display_name is NULL.
  update atum_private.company_ai_agents set display_name = repeat('界', 120) || ' CoS' where company = v_long_company;

  -- 80-character custom v1.1 name fixture.
  insert into atum.principals(kind) values ('organization') returning id into v_custom80_company;
  insert into atum_private.company_workspaces(principal, issuer, display_name, created_by, owner, onboarding_locale)
    values (v_custom80_company, v_issuer, 'Custom80 Co', v_owner, v_owner, 'en');
  insert into atum_private.company_memberships(company, member, role, state, invited_by, accepted_at, admission_epoch)
    values (v_custom80_company, v_owner, 'admin', 'active', v_owner, clock_timestamp(), 1);
  perform atum.company_ai_ensure(v_custom80_company);
  perform atum.company_ai_assignment_work(v_controller, v_digest, null);
  perform atum.company_ai_identity_bound(v_controller, v_digest, j.company, j.agent, j.executor,
    v_issuer, 'MAS0648C80', '@agent-06480000000000000005:' || v_hs)
    from atum_private.company_ai_identity_jobs j where j.company = v_custom80_company;

  insert into pg_temp.fx values
    ('issuer', v_issuer), ('hs', v_hs),
    ('owner', v_owner::text), ('owner2', v_owner2::text),
    ('admin', v_admin::text), ('member', v_member::text), ('other_owner', v_other_owner::text),
    ('company', v_company::text), ('other_company', v_other_company::text),
    ('prebind_company', v_prebind_company::text), ('retire_company', v_retire_company::text),
    ('long_company', v_long_company::text), ('custom80_company', v_custom80_company::text),
    ('controller', v_controller::text), ('digest', v_digest),
    ('agent', v_agent::text), ('executor', v_executor::text),
    ('other_agent', v_other_agent::text), ('other_executor', v_other_executor::text),
    ('prebind_agent', v_prebind_agent::text), ('prebind_executor', v_prebind_executor::text),
    ('priv_exec', v_priv_exec::text), ('priv_agent', v_priv_agent::text),
    ('company_cos_bot', (select id::text from atum_private.company_bots where company = v_company and is_default_cos)),
    ('other_cos_bot', (select id::text from atum_private.company_bots where company = v_other_company and is_default_cos));
end $$;

select ok((atum.company_bot_profile_reconcile_work(pg_temp.u('controller'),
  (select v from pg_temp.fx where k = 'digest'))->'items') @>
  jsonb_build_array(jsonb_build_object('companyId', pg_temp.u('company'))),
  'newly bound private bot re-enters work at the same profile revision');
select is(atum.company_bot_profile_reconcile_plan(pg_temp.u('controller'),
  (select v from pg_temp.fx where k = 'digest'), pg_temp.u('company'))->>'needsReconcile',
  'true', 'private bot still needs the profile after shared-only completion');
select is(atum.company_bot_profile_reconcile_complete(pg_temp.u('controller'),
  (select v from pg_temp.fx where k = 'digest'), pg_temp.u('company'), 1,
  array[pg_temp.u('agent'), pg_temp.u('priv_agent')])->>'applied', 'true',
  'same revision can be completed for the expanded target set');
select is(atum.company_bot_profile_reconcile_plan(pg_temp.u('controller'),
  (select v from pg_temp.fx where k = 'digest'), pg_temp.u('company'))->>'needsReconcile',
  'false', 'completed shared and private targets need no further update');

-- ── 3. Names, fallback C-01 / C-01b, and 80-char v1.1 custom name (§4.1, §5.4 #5) ──────
select is(atum.company_bot_profile_read(pg_temp.u('owner'), pg_temp.u('company'))->>'displayName',
  'Trợ lý SKINEXA', 'C-01 Vietnamese default name resolves cleanly for unnamed SKINEXA');
select is(atum.company_bot_profile_read(pg_temp.u('owner'), pg_temp.u('company'))->>'isNamed',
  'false', 'unnamed company reports isNamed=false');
select is(atum.company_bot_profile_read(pg_temp.u('owner'), pg_temp.u('long_company'))->>'displayName',
  'Assistant', 'C-01b fallback applies when 120-char company name exceeds 40-char personal rule');
select is((select display_name from atum_private.company_ai_agents where company = pg_temp.u('long_company')),
  repeat('界', 120) || ' CoS', '124-char legacy company_ai_agents.display_name remains untouched');

-- 80-char custom v1.1 name write succeeds on v1.1 wrapper and reads verbatim on new pack.
select is(
  atum.company_ai_profile_write(pg_temp.u('owner'), pg_temp.u('custom80_company'), jsonb_build_object(
    'schemaVersion', 1, 'requestId', gen_random_uuid(), 'expectedRevision', 1,
    'displayName', repeat('A', 80)
  ))->>'displayName',
  repeat('A', 80), 'v1.1 wrapper keeps 80-char displayName rule'
);
select is(
  atum.company_bot_profile_read(pg_temp.u('owner'), pg_temp.u('custom80_company'))->>'displayName',
  repeat('A', 80), 'new pack reads stored 80-char legacy custom name verbatim'
);

-- ── 4. Unnamed + provisioned avatar-only write on BOTH v1.1 and new pack (§5.4 #12) ────
select set_config('t0648.legacy_before',
  (select display_name from atum_private.company_ai_agents where company = pg_temp.u('company')), true);
select is(
  atum.company_ai_profile_write(pg_temp.u('owner'), pg_temp.u('company'), jsonb_build_object(
    'schemaVersion', 1, 'requestId', gen_random_uuid(), 'expectedRevision', 1,
    'avatarMxc', 'mxc://' || (select v from pg_temp.fx where k = 'hs') || '/avatar1'
  ))->>'profileRevision',
  '2', 'v1.1 avatar-only write on unnamed provisioned company succeeds'
);
select is(
  atum.company_ai_profile_read(pg_temp.u('owner'), pg_temp.u('company'))->>'displayName',
  'Trợ lý SKINEXA', 'v1.1 read returns effective computed default name'
);
select is(
  atum.company_ai_profile_read(pg_temp.u('owner'), pg_temp.u('company'))#>>'{agent,displayName}',
  'Trợ lý SKINEXA', 'v1.1 agent.displayName equals top-level displayName'
);
select is(
  atum.company_bot_profile_read(pg_temp.u('owner'), pg_temp.u('company'))->>'profileRevision',
  '2', 'new pack shares exact profileRevision counter with v1.1'
);
select is(
  (select display_name from atum_private.company_ai_agents where company = pg_temp.u('company')),
  current_setting('t0648.legacy_before'),
  'company_ai_agents.display_name remains non-null and byte-identical after v1.1 avatar-only write'
);

select is(
  atum.company_bot_profile_write(pg_temp.u('owner'), pg_temp.u('company'), jsonb_build_object(
    'schemaVersion', 1, 'requestId', gen_random_uuid(), 'expectedProfileRevision', 2,
    'avatarMxc', 'mxc://' || (select v from pg_temp.fx where k = 'hs') || '/avatar2'
  ))->>'profileRevision',
  '3', 'new pack avatar-only write on unnamed provisioned company succeeds'
);
select is(
  atum.company_ai_profile_read(pg_temp.u('owner'), pg_temp.u('company'))->>'profileRevision',
  '3', 'v1.1 read reflects new pack profileRevision bump'
);
select is(
  atum.company_bot_profile_read(pg_temp.u('owner'), pg_temp.u('company'))->>'definitionRevision',
  '1', 'avatar-only write does not bump definitionRevision'
);
select is(
  (select display_name from atum_private.company_ai_agents where company = pg_temp.u('company')),
  current_setting('t0648.legacy_before'),
  'company_ai_agents.display_name stays untouched after new-pack avatar-only write'
);

-- Stale revision conflicts from both v1.1 and new pack (§5.4 #4).
select throws_ok(format(
  'select atum.company_ai_profile_write(%L, %L, %L::jsonb)',
  pg_temp.u('owner'), pg_temp.u('company'),
  jsonb_build_object('schemaVersion', 1, 'requestId', gen_random_uuid(), 'expectedRevision', 2, 'notes', 'stale')::text
), 'PT409', 'matrix_request_conflict', 'stale revision on v1.1 write conflicts');
select throws_ok(format(
  'select atum.company_bot_profile_write(%L, %L, %L::jsonb)',
  pg_temp.u('owner'), pg_temp.u('company'),
  jsonb_build_object('schemaVersion', 1, 'requestId', gen_random_uuid(), 'expectedProfileRevision', 2, 'displayName', 'Evelyn')::text
), 'PT409', 'revision_conflict', 'stale revision on new pack write conflicts');

-- ── 5. Avatar homeserver restriction (§5.4 #7) ─────────────────────────────────────────
select throws_ok(format(
  'select atum.company_bot_profile_write(%L, %L, %L::jsonb)',
  pg_temp.u('owner'), pg_temp.u('company'),
  jsonb_build_object('schemaVersion', 1, 'requestId', gen_random_uuid(), 'expectedProfileRevision', 3,
    'avatarMxc', 'https://evil.example/bot.png')::text
), '22023', 'matrix_invalid', 'HTTPS avatar URL is rejected');
select throws_ok(format(
  'select atum.company_bot_profile_write(%L, %L, %L::jsonb)',
  pg_temp.u('owner'), pg_temp.u('company'),
  jsonb_build_object('schemaVersion', 1, 'requestId', gen_random_uuid(), 'expectedProfileRevision', 3,
    'avatarMxc', 'mxc://foreign.homeserver.invalid/avatar9')::text
), '22023', 'matrix_invalid', 'foreign homeserver mxc:// avatar is rejected');

-- ── 6. Definition save, idempotent re-apply, non-owner & fleet exclusion (§4.2, §4.4) ──
select set_config('t0648.def_req', gen_random_uuid()::text, true);
select set_config('t0648.def_res', atum.company_bot_profile_write(
  pg_temp.u('owner'), pg_temp.u('company'),
  jsonb_build_object(
    'schemaVersion', 1,
    'requestId', current_setting('t0648.def_req'),
    'expectedProfileRevision', 3,
    'displayName', 'Evelyn',
    'definition', jsonb_build_object(
      'schema_version', 1,
      'soul', 'SECRET_SKINEXA_MARKER_0648',
      'model_alias', 'openai/gpt-6-luna',
      'reasoning', null,
      'skills', '[]'::jsonb
    )
  )
)::text, true);

select is(current_setting('t0648.def_res')::jsonb->>'displayName', 'Evelyn', 'owner saves canonical name Evelyn');
select is(current_setting('t0648.def_res')::jsonb->>'profileRevision', '4', 'name+definition write bumps profileRevision');
select is(current_setting('t0648.def_res')::jsonb->>'definitionRevision', '2', 'name+definition write bumps definitionRevision');
select is(current_setting('t0648.def_res')::jsonb#>>'{definition,soul}', 'SECRET_SKINEXA_MARKER_0648', 'owner reads back planted definition');

-- Idempotent re-apply with a new requestId at prior revision returns same state without bumping revision.
select is(atum.company_bot_profile_write(
  pg_temp.u('owner'), pg_temp.u('company'),
  jsonb_build_object(
    'schemaVersion', 1,
    'requestId', gen_random_uuid(),
    'expectedProfileRevision', 3,
    'displayName', 'Evelyn',
    'definition', jsonb_build_object(
      'schema_version', 1,
      'soul', 'SECRET_SKINEXA_MARKER_0648',
      'model_alias', 'openai/gpt-6-luna',
      'reasoning', null,
      'skills', '[]'::jsonb
    )
  )
)->>'profileRevision', '4', 'idempotent re-apply does not bump profileRevision');

-- Non-owners NEVER see definition or marker instruction; admin fleet list NEVER leaks it.
select ok(not (atum.company_bot_profile_read(pg_temp.u('admin'), pg_temp.u('company')) ? 'definition')
  and position('SECRET_SKINEXA_MARKER_0648' in atum.company_bot_profile_read(pg_temp.u('admin'), pg_temp.u('company'))::text) = 0,
  'admin profile read excludes definition and instructions');
select ok(not (atum.company_bot_profile_read(pg_temp.u('member'), pg_temp.u('company')) ? 'definition')
  and position('SECRET_SKINEXA_MARKER_0648' in atum.company_bot_profile_read(pg_temp.u('member'), pg_temp.u('company'))::text) = 0,
  'member profile read excludes definition and instructions');

-- Plant a value in legacy company_bots.soul_md and verify canonical bot allowlist NEVER emits soul_md or public_bio.
update atum_private.company_bots
  set soul_md = 'LEGACY_BOT_SOUL_SHOULD_NOT_LEAK', public_bio = 'LEGACY_PUBLIC_BIO_SHOULD_NOT_LEAK'
  where id = pg_temp.u('company_cos_bot');
select ok(
  position('SECRET_SKINEXA_MARKER_0648' in atum.company_bot_list(pg_temp.u('admin'), pg_temp.u('company'))::text) = 0
  and position('LEGACY_BOT_SOUL_SHOULD_NOT_LEAK' in atum.company_bot_list(pg_temp.u('admin'), pg_temp.u('company'))::text) = 0
  and position('LEGACY_PUBLIC_BIO_SHOULD_NOT_LEAK' in atum.company_bot_list(pg_temp.u('admin'), pg_temp.u('company'))::text) = 0,
  'admin fleet list response never contains owner instructions, soul_md, or public_bio for canonical bot'
);

-- ── 7. Controller definition head/body read & same-revision company isolation (§4.4) ───
select lives_ok(format(
  'select atum.company_bot_profile_write(%L, %L, %L::jsonb)',
  pg_temp.u('other_owner'), pg_temp.u('other_company'),
  jsonb_build_object(
    'schemaVersion', 1, 'requestId', gen_random_uuid(), 'expectedProfileRevision', 1,
    'displayName', 'Beta Bot',
    'definition', jsonb_build_object(
      'schema_version', 1, 'soul', 'BETA_ONLY_INSTRUCTION_0648',
      'model_alias', 'openai/gpt-6-luna', 'reasoning', null, 'skills', '[]'::jsonb
    )
  )::text
), 'second company reaches identical definition_revision=2 with different instructions');

-- Both companies are at definition_revision = 2!
select is(
  atum.company_bot_definition_read(pg_temp.u('controller'), (select v from pg_temp.fx where k = 'digest'), pg_temp.u('executor'), false)->>'definitionRevision',
  '2', 'shared executor head read returns definitionRevision=2'
);
select ok(
  not (atum.company_bot_definition_read(pg_temp.u('controller'), (select v from pg_temp.fx where k = 'digest'), pg_temp.u('executor'), false) ? 'definition'),
  'head read omits definition body'
);
select is(
  atum.company_bot_definition_read(pg_temp.u('controller'), (select v from pg_temp.fx where k = 'digest'), pg_temp.u('executor'), true)#>>'{definition,soul}',
  'SECRET_SKINEXA_MARKER_0648', 'company A shared executor receives only company A instructions'
);
select is(
  atum.company_bot_definition_read(pg_temp.u('controller'), (select v from pg_temp.fx where k = 'digest'), pg_temp.u('priv_exec'), true)#>>'{definition,soul}',
  'SECRET_SKINEXA_MARKER_0648', 'company A private CoS executor receives company A instructions'
);
select is(
  atum.company_bot_definition_read(pg_temp.u('controller'), (select v from pg_temp.fx where k = 'digest'), pg_temp.u('other_executor'), true)#>>'{definition,soul}',
  'BETA_ONLY_INSTRUCTION_0648', 'company B executor at same definition_revision=2 receives only company B instructions'
);
select throws_ok(format(
  'select atum.company_bot_definition_read(%L, %L, %L, false)',
  gen_random_uuid(), (select v from pg_temp.fx where k = 'digest'), pg_temp.u('executor')
), 'P0001', 'matrix_denied', 'unauthorized controller denied on definition head read');

-- ── 8. Handles: reserve -> hold-for-company -> assign -> resolve + negatives (§4.3) ────
select is(
  atum.alias_operator_reserve('ops-0648', 'evelyn_bot', 'Reserve Skinexa bot handle', gen_random_uuid())->>'state',
  'reserved', 'operator reserves evelyn_bot'
);
select is(
  atum.alias_operator_hold_company('ops-0648', 'evelyn_bot', pg_temp.u('company'), 'Hold for Skinexa', gen_random_uuid())->>'state',
  'held_unassigned', 'operator holds reserved evelyn_bot for Skinexa'
);
-- Another company's owner refused on Skinexa's held handle.
select throws_ok(format(
  'select atum.company_bot_handle(%L, %L, %L, %L)',
  pg_temp.u('other_owner'), pg_temp.u('other_company'), 'evelyn_bot', gen_random_uuid()
), 'PT409', 'alias_unavailable', 'other company owner cannot take company-held handle');
-- Human alias_claim refused on company-held handle.
select throws_ok(format(
  'select atum.alias_claim(%L, %L, %L, %L)',
  pg_temp.u('owner'), pg_temp.u('owner'), 'evelyn_bot', gen_random_uuid()
), '22023', 'alias_bot_suffix_reserved', 'human cannot claim _bot handle');
-- Personal agent alias_claim refused on company-held handle.
do $$
declare v_personal_agent uuid;
begin
  insert into atum.principals(kind) values ('agent') returning id into v_personal_agent;
  insert into atum.matrix_agents(owner, principal, issuer, mas_user, matrix_user)
    values (pg_temp.u('owner'), v_personal_agent, (select v from pg_temp.fx where k = 'issuer'),
      'MASPERS0648', '@agent-06480000000000000099:' || (select v from pg_temp.fx where k = 'hs'));
  insert into pg_temp.fx values ('personal_agent', v_personal_agent::text);
end $$;
select throws_ok(format(
  'select atum.alias_claim(%L, %L, %L, %L)',
  pg_temp.u('owner'), pg_temp.u('personal_agent'), 'evelyn_bot', gen_random_uuid()
), 'PT409', 'alias_unavailable', 'human alias_claim for personal agent cannot take company-held handle');

-- Skinexa owner claims evelyn_bot onto bound Skinexa agent!
select set_config('t0648.handle_req', gen_random_uuid()::text, true);
select set_config('t0648.handle_res', atum.company_bot_handle(
  pg_temp.u('owner'), pg_temp.u('company'), '@evelyn_bot', current_setting('t0648.handle_req')::uuid
)::text, true);
select is(current_setting('t0648.handle_res')::jsonb->>'state', 'assigned', 'owner assigns company-held evelyn_bot');
select is(atum.alias_lookup('evelyn_bot')->>'principal', pg_temp.u('agent')::text,
  'alias_lookup resolves evelyn_bot to Skinexa bound agent');
-- Exact replay returns replayed=true.
select is(atum.company_bot_handle(
  pg_temp.u('owner'), pg_temp.u('company'), 'evelyn_bot', current_setting('t0648.handle_req')::uuid
)->>'replayed', 'true', 'exact company_bot_handle replay succeeds');

-- Voluntary rename once succeeds, second within 30 days returns PT429.
select is(atum.company_bot_handle(
  pg_temp.u('owner'), pg_temp.u('company'), 'evelyn_two_bot', gen_random_uuid()
)->>'handle', 'evelyn_two_bot', 'first voluntary rename succeeds');
select throws_ok(format(
  'select atum.company_bot_handle(%L, %L, %L, %L)',
  pg_temp.u('owner'), pg_temp.u('company'), 'evelyn_three_bot', gen_random_uuid()
), 'PT429', 'alias_rename_too_soon', 'second voluntary rename inside 30 days returns PT429');

-- ── 9. Single pending hold: hold A -> choose B -> bind -> reconcile (§4.3, §5.4 #13) ───
select is(atum.company_bot_handle(
  pg_temp.u('owner'), pg_temp.u('prebind_company'), 'alpha_prebind_bot', gen_random_uuid()
)->>'state', 'held_unassigned', 'pre-binding handle A placed in pending company hold');
select is(atum.company_bot_handle(
  pg_temp.u('owner'), pg_temp.u('prebind_company'), 'beta_prebind_bot', gen_random_uuid()
)->>'state', 'held_unassigned', 'choosing B before binding places B in pending hold');
select is((select state from atum_private.aliases where handle = 'alpha_prebind_bot'), 'available',
  'choosing B immediately releases pending hold A back to available');
select is((select count(*)::int from atum_private.alias_events where handle = 'alpha_prebind_bot' and action = 'release'),
  1, 'exactly one release audit event recorded for A');
select is((select count(*)::int from atum_private.aliases where state = 'held_unassigned' and holder = pg_temp.u('prebind_company') and held_until is null),
  1, 'company holds at most one pending pre-binding name');

-- Exercise the named provisioning path used by Shell, including its generated alias.
select lives_ok(format(
  'select atum.company_ai_identity_bound_named(%L, %L, %L, %L, %L, %L, %L, %L, %L)',
  pg_temp.u('controller'), (select v from pg_temp.fx where k = 'digest'),
  pg_temp.u('prebind_company'), pg_temp.u('prebind_agent'), pg_temp.u('prebind_executor'),
  (select v from pg_temp.fx where k = 'issuer'), 'MAS0648PRE',
  '@agent-06480000000000000006:' || (select v from pg_temp.fx where k = 'hs'), 'Prebind Assistant'
), 'prebind company agent binds cleanly');
select is((select profile_revision from atum_private.company_ai_agents where company = pg_temp.u('prebind_company')),
  3::bigint, 'agent created after profile writes inherits the canonical revision');
select set_config('t0648.rec_plan', atum.company_bot_profile_reconcile_plan(
  pg_temp.u('controller'), (select v from pg_temp.fx where k = 'digest'), pg_temp.u('prebind_company')
)::text, true);
select is(current_setting('t0648.rec_plan')::jsonb->>'handle', 'beta_prebind_bot',
  'reconcile plan assigns pending hold B onto bound agent');
select is(atum.alias_lookup('beta_prebind_bot')->>'principal', pg_temp.u('prebind_agent')::text,
  'alias_lookup resolves B to bound agent after reconcile');

-- Reconcile completion is revision-ordered: out-of-order older revision is a no-op (§5.4 #6).
select is(atum.company_bot_profile_reconcile_complete(
  pg_temp.u('controller'), (select v from pg_temp.fx where k = 'digest'), pg_temp.u('prebind_company'), 3, array[pg_temp.u('prebind_agent')]
)->>'applied', 'true', 'reconcile complete applies current revision');
select is(atum.company_bot_profile_reconcile_complete(
  pg_temp.u('controller'), (select v from pg_temp.fx where k = 'digest'), pg_temp.u('prebind_company'), 2, array[pg_temp.u('prebind_agent')]
)->>'applied', 'false', 'out-of-order older revision reconcile is a no-op');
select is(atum.company_bot_profile_reconcile_complete(
  pg_temp.u('controller'), (select v from pg_temp.fx where k = 'digest'), pg_temp.u('prebind_company'), 2, array[pg_temp.u('prebind_agent')]
)->>'reconciledProfileRevision', '3', 'reconciledProfileRevision never moves backwards');
select is(atum.company_bot_profile_reconcile_plan(pg_temp.u('controller'),
  (select v from pg_temp.fx where k = 'digest'), pg_temp.u('prebind_company'))->>'needsReconcile',
  'true', 'late Matrix writes schedule repair from the latest revision');

-- Retiring a workspace releases its pending hold back to available.
select is(atum.company_bot_handle(
  pg_temp.u('owner'), pg_temp.u('retire_company'), 'retire_hold_bot', gen_random_uuid()
)->>'state', 'held_unassigned', 'pending hold placed on retiring company');
update atum_private.company_workspaces set retired_at = clock_timestamp() where principal = pg_temp.u('retire_company');
select is((select state from atum_private.aliases where handle = 'retire_hold_bot'), 'available',
  'retiring workspace releases pending hold back to available');
select is((select count(*)::int from atum_private.alias_events where handle = 'retire_hold_bot' and action = 'release'),
  1, 'workspace retirement writes audited release event');

-- ── 10. Five-actor matrix on every owner-only writer (incl. former owner replay!) ──────
-- Record a v1.1 request and a new-pack request by current owner before ownership transfer.
select set_config('t0648.v11_req', gen_random_uuid()::text, true);
select lives_ok(format(
  'select atum.company_ai_profile_write(%L, %L, %L::jsonb)',
  pg_temp.u('owner'), pg_temp.u('company'),
  jsonb_build_object('schemaVersion', 1, 'requestId', current_setting('t0648.v11_req'), 'expectedRevision', 6, 'notes', 'before transfer')::text
), 'current owner succeeds on v1.1 write before transfer');

-- Admin, member, and other-company owner are refused on EVERY owner-only writer.
select throws_ok(format(
  'select atum.company_bot_profile_write(%L, %L, %L::jsonb)',
  pg_temp.u('admin'), pg_temp.u('company'),
  jsonb_build_object('schemaVersion', 1, 'requestId', gen_random_uuid(), 'expectedProfileRevision', 7, 'displayName', 'AdminTry')::text
), 'P0001', 'matrix_denied', 'admin denied on company_bot_profile_write');
select throws_ok(format(
  'select atum.company_bot_profile_write(%L, %L, %L::jsonb)',
  pg_temp.u('member'), pg_temp.u('company'),
  jsonb_build_object('schemaVersion', 1, 'requestId', gen_random_uuid(), 'expectedProfileRevision', 7, 'displayName', 'MemberTry')::text
), 'P0001', 'matrix_denied', 'member denied on company_bot_profile_write');
select throws_ok(format(
  'select atum.company_bot_profile_write(%L, %L, %L::jsonb)',
  pg_temp.u('other_owner'), pg_temp.u('company'),
  jsonb_build_object('schemaVersion', 1, 'requestId', gen_random_uuid(), 'expectedProfileRevision', 7, 'displayName', 'OtherTry')::text
), 'P0001', 'matrix_denied', 'other-company owner denied on company_bot_profile_write');

select throws_ok(format(
  'select atum.company_bot_handle(%L, %L, %L, %L)',
  pg_temp.u('admin'), pg_temp.u('company'), 'admin_try_bot', gen_random_uuid()
), '42501', 'alias_denied', 'admin denied on company_bot_handle');
select throws_ok(format(
  'select atum.company_bot_handle(%L, %L, %L, %L)',
  pg_temp.u('member'), pg_temp.u('company'), 'member_try_bot', gen_random_uuid()
), '42501', 'alias_denied', 'member denied on company_bot_handle');
select throws_ok(format(
  'select atum.company_bot_handle(%L, %L, %L, %L)',
  pg_temp.u('other_owner'), pg_temp.u('company'), 'other_try_bot', gen_random_uuid()
), '42501', 'alias_denied', 'other-company owner denied on company_bot_handle');

-- Fleet canonical bot narrowing: identity/definition rejected for everyone, state owner-only, cross-company bot refused.
select throws_ok(format(
  'select atum.company_bot_update(%L, %L, %L, 1, %L::jsonb)',
  pg_temp.u('owner'), pg_temp.u('company'), pg_temp.u('company_cos_bot'), '{"displayName":"Bypass"}'
), 'P0001', 'matrix_invalid', 'canonical bot rejects displayName mutation even for owner');
select throws_ok(format(
  'select atum.company_bot_update(%L, %L, %L, 1, %L::jsonb)',
  pg_temp.u('owner'), pg_temp.u('company'), pg_temp.u('company_cos_bot'), '{"soulMd":"Bypass"}'
), 'P0001', 'matrix_invalid', 'canonical bot rejects soulMd mutation even for owner');
select throws_ok(format(
  'select atum.company_bot_update(%L, %L, %L, 1, %L::jsonb)',
  pg_temp.u('admin'), pg_temp.u('company'), pg_temp.u('company_cos_bot'), '{"state":"paused"}'
), 'P0001', 'matrix_denied', 'admin denied pausing canonical bot');
select throws_ok(format(
  'select atum.company_bot_retire(%L, %L, %L, 1)',
  pg_temp.u('admin'), pg_temp.u('company'), pg_temp.u('company_cos_bot')
), 'P0001', 'matrix_denied', 'admin denied retiring canonical bot');
select throws_ok(format(
  'select atum.company_bot_ensure_default_cos(%L, %L)',
  pg_temp.u('admin'), pg_temp.u('company')
), 'P0001', 'matrix_denied', 'admin denied on company_bot_ensure_default_cos');
select throws_ok(format(
  'select atum.company_bot_update(%L, %L, %L, 1, %L::jsonb)',
  pg_temp.u('owner'), pg_temp.u('company'), pg_temp.u('other_cos_bot'), '{"state":"paused"}'
), 'P0001', 'matrix_not_found', 'cross-company bot ID refused on company_bot_update');
select throws_ok(format(
  'select atum.company_bot_create(%L, %L, %L::jsonb)',
  pg_temp.u('owner'), pg_temp.u('company'),
  '{"botKind":"cos","audienceTier":"owner_admin","displayName":"Second","roleTitle":"CoS"}'
), 'P0001', 'matrix_invalid', 'cannot create second cos bot via fleet API');

-- Transfer ownership from owner -> owner2 and verify former owner is denied on BOTH fresh AND replayed requests!
select lives_ok(format(
  'select atum.company_admin_command(%L, %L, %L, null, %L::jsonb)',
  pg_temp.u('owner'), 'transfer-owner', pg_temp.u('company'),
  jsonb_build_object(
    'requestId', gen_random_uuid(),
    'targetMemberRef', atum_private.company_member_ref(pg_temp.u('company'), pg_temp.u('owner2')),
    'expectedAuthorityGeneration', (select generation from atum_private.company_workspaces where principal = pg_temp.u('company'))
  )::text
), 'ownership transfers from owner to owner2');

-- Former owner: FRESH requests denied.
select throws_ok(format(
  'select atum.company_bot_profile_write(%L, %L, %L::jsonb)',
  pg_temp.u('owner'), pg_temp.u('company'),
  jsonb_build_object('schemaVersion', 1, 'requestId', gen_random_uuid(), 'expectedProfileRevision', 7, 'displayName', 'FormerFresh')::text
), 'P0001', 'matrix_denied', 'former owner denied on fresh company_bot_profile_write');
select throws_ok(format(
  'select atum.company_ai_profile_write(%L, %L, %L::jsonb)',
  pg_temp.u('owner'), pg_temp.u('company'),
  jsonb_build_object('schemaVersion', 1, 'requestId', gen_random_uuid(), 'expectedRevision', 7, 'notes', 'FormerFresh')::text
), 'P0001', 'matrix_denied', 'former owner denied on fresh v1.1 company_ai_profile_write');
select throws_ok(format(
  'select atum.company_bot_handle(%L, %L, %L, %L)',
  pg_temp.u('owner'), pg_temp.u('company'), 'former_fresh_bot', gen_random_uuid()
), '42501', 'alias_denied', 'former owner denied on fresh company_bot_handle');

-- Former owner: REPLAYED requests ALSO denied (owner check happens BEFORE receipt replay!).
select throws_ok(format(
  'select atum.company_bot_profile_write(%L, %L, %L::jsonb)',
  pg_temp.u('owner'), pg_temp.u('company'),
  jsonb_build_object(
    'schemaVersion', 1, 'requestId', current_setting('t0648.def_req'), 'expectedProfileRevision', 3,
    'displayName', 'Evelyn',
    'definition', jsonb_build_object('schema_version', 1, 'soul', 'SECRET_SKINEXA_MARKER_0648',
      'model_alias', 'openai/gpt-6-luna', 'reasoning', null, 'skills', '[]'::jsonb)
  )::text
), 'P0001', 'matrix_denied', 'former owner denied on REPLAYED company_bot_profile_write');
select throws_ok(format(
  'select atum.company_ai_profile_write(%L, %L, %L::jsonb)',
  pg_temp.u('owner'), pg_temp.u('company'),
  jsonb_build_object('schemaVersion', 1, 'requestId', current_setting('t0648.v11_req'), 'expectedRevision', 6, 'notes', 'before transfer')::text
), 'P0001', 'matrix_denied', 'former owner denied on REPLAYED v1.1 company_ai_profile_write');
select throws_ok(format(
  'select atum.company_bot_handle(%L, %L, %L, %L)',
  pg_temp.u('owner'), pg_temp.u('company'), 'evelyn_bot', current_setting('t0648.handle_req')::uuid
), '42501', 'alias_denied', 'former owner denied on REPLAYED company_bot_handle');

-- New owner (owner2) succeeds!
select is(
  atum.company_bot_profile_write(pg_temp.u('owner2'), pg_temp.u('company'), jsonb_build_object(
    'schemaVersion', 1, 'requestId', gen_random_uuid(), 'expectedProfileRevision', 7, 'displayName', 'Evelyn New'
  ))->>'displayName',
  'Evelyn New', 'new owner after transfer can edit canonical profile'
);

-- ── 11. Create-with-bot transaction ordering & non-fatal handle collision (§4.1, §5.4 #3) ─
select set_config('t0648.c12_req', gen_random_uuid()::text, true);
select set_config('t0648.c12_res', atum.company_workspace_create_v12(pg_temp.u('owner2'), jsonb_build_object(
  'requestId', current_setting('t0648.c12_req'),
  'displayName', 'Evelyn Studio',
  'bot', jsonb_build_object(
    'displayName', 'Evelyn',
    'handle', '@evelyn_studio_bot',
    'avatarMxc', 'mxc://' || (select v from pg_temp.fx where k = 'hs') || '/preset01'
  )
))::text, true);

select is(current_setting('t0648.c12_res')::jsonb#>>'{bot,displayName}', 'Evelyn', 'create-with-bot returns chosen bot name');
select is(current_setting('t0648.c12_res')::jsonb#>>'{bot,handle}', 'evelyn_studio_bot', 'create-with-bot holds available handle');
select is(current_setting('t0648.c12_res')::jsonb#>>'{bot,handleStatus}', 'pending', 'create-with-bot reports pending handleStatus');
select ok(
  (select body like '%Evelyn%' and body not like '%Chief of Staff%' and body not like '%CoS%' and char_length(body) <= 240
   from atum_private.company_onboarding_welcomes
   where company = (current_setting('t0648.c12_res')::jsonb#>>'{company,id}')::uuid),
  '#general welcome body names Evelyn and contains no banned CoS words'
);
select ok(
  exists (
    select 1 from atum_private.company_board_cards c, jsonb_array_elements(c.checklist) item
    where c.company = (current_setting('t0648.c12_res')::jsonb#>>'{company,id}')::uuid
      and item->>'text' like '%@Evelyn%'
  ),
  'getting_started board checklist also names @Evelyn inside same transaction'
);
-- Exact replay returns identical payload.
select is(
  atum.company_workspace_create_v12(pg_temp.u('owner2'), jsonb_build_object(
    'requestId', current_setting('t0648.c12_req'),
    'displayName', 'Evelyn Studio',
    'bot', jsonb_build_object(
      'displayName', 'Evelyn',
      'handle', '@evelyn_studio_bot',
      'avatarMxc', 'mxc://' || (select v from pg_temp.fx where k = 'hs') || '/preset01'
    )
  ))::text,
  current_setting('t0648.c12_res'),
  'create-with-bot exact replay returns identical result'
);

-- Create-with-bot with an UNAVAILABLE handle commits workspace with handle unset!
select set_config('t0648.c12_col', atum.company_workspace_create_v12(pg_temp.u('owner2'), jsonb_build_object(
  'requestId', gen_random_uuid(),
  'displayName', 'Collision Studio',
  'bot', jsonb_build_object('displayName', 'Nova', 'handle', '@evelyn_studio_bot')
))::text, true);
select is(current_setting('t0648.c12_col')::jsonb#>>'{bot,handle}', null,
  'unavailable handle leaves handle unset without failing workspace creation');
select is(current_setting('t0648.c12_col')::jsonb#>>'{bot,handleStatus}', 'unavailable',
  'unavailable handle reports handleStatus=unavailable');
select is(current_setting('t0648.c12_col')::jsonb#>>'{bot,displayName}', 'Nova',
  'chosen bot displayName still persisted on unavailable-handle create');

-- Frozen v1.1 client omitting bot gets computed default and zero banned words.
select set_config('t0648.v11_create', atum.company_workspace_command_v11(pg_temp.u('owner2'), 'create', null,
  jsonb_build_object('requestId', gen_random_uuid(), 'displayName', 'Frozen Client Co'))#>>'{company,id}', true);
select ok(
  (select body not like '%Chief of Staff%' and body not like '%CoS%' and char_length(body) <= 240
     and (body like '%Frozen Client Co Assistant%' or body like '%Trợ lý Frozen Client Co%')
   from atum_private.company_onboarding_welcomes
   where company = current_setting('t0648.v11_create')::uuid),
  'frozen v1.1 create produces computed default welcome with zero banned words'
);

select * from finish();
rollback;
