\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();

-- ── 1. Schema, RLS, client-trust invariant & RPC security boundaries ─────────

select ok(
  c.relrowsecurity
  and not exists (
    select 1 from aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) a
    where a.grantee <> c.relowner
  )
  and not has_table_privilege('anon', c.oid, 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('authenticated', c.oid, 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE')
  and not has_table_privilege('service_role', c.oid, 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('ledger_service', c.oid, 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('atum_drive_ingress', c.oid, 'SELECT,INSERT,UPDATE,DELETE'),
  'atum_private.company_member_descriptions has RLS and owner-only table privileges'
)
from pg_class c
join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'atum_private'
  and c.relkind = 'r'
  and c.relname = 'company_member_descriptions';

select ok(
  p.prosecdef
  and p.proconfig @> array['search_path=pg_catalog, pg_temp']
  and has_function_privilege('service_role', p.oid, 'EXECUTE')
  and not has_function_privilege('anon', p.oid, 'EXECUTE')
  and not has_function_privilege('authenticated', p.oid, 'EXECUTE')
  and not has_function_privilege('ledger_service', p.oid, 'EXECUTE')
  and not has_function_privilege('atum_drive_ingress', p.oid, 'EXECUTE')
  and not has_function_privilege('atum_ratelimit_preparer', p.oid, 'EXECUTE'),
  'atum.' || p.proname || ' has pinned SECURITY DEFINER service_role-only boundary'
)
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'atum'
  and p.proname in ('company_people_roles_read', 'company_member_description_write')
order by p.proname;

select ok(
  not has_function_privilege('service_role', p.oid, 'EXECUTE')
  and not has_function_privilege('anon', p.oid, 'EXECUTE')
  and not has_function_privilege('authenticated', p.oid, 'EXECUTE')
  and not has_function_privilege('ledger_service', p.oid, 'EXECUTE')
  and not has_function_privilege('atum_drive_ingress', p.oid, 'EXECUTE'),
  'atum_private.' || p.proname || ' has empty non-owner execute grants'
)
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'atum_private'
  and p.proname in (
    'company_description_sanitize_title',
    'company_description_json',
    'company_description_guard_update',
    'company_description_member_cleanup',
    'company_descriptions_erase_principal'
  )
order by p.proname;

-- Verify 0636 preserves BOTH 0617's and 0635's contiguous markers and registers right after 0635.
select ok(
  position(
    'perform atum_private.capture_erase_principal(p);' || E'\n delete from atum_private.guest_contacts where owner=p;'
    in pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure)
  ) > 0,
  '0636 preserves 0617 contiguous capture_erase_principal + guest_contacts sequence'
);
select ok(
  position(
    'delete from atum_private.guest_contacts where owner=p;' || E'\n perform atum_private.contacts_erase_principal(p);'
    in pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure)
  ) > 0,
  '0636 preserves 0635 contiguous guest_contacts + contacts_erase_principal sequence'
);
select ok(
  position(
    'perform atum_private.contacts_erase_principal(p);' || E'\n perform atum_private.company_descriptions_erase_principal(p);'
    in pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure)
  ) > 0,
  '0636 registers company_descriptions_erase_principal right after contacts_erase_principal'
);

-- ── 2. Zero permission effect (Way 1: pg_proc catalogue proof) ───────────────

select is(
  coalesce((
    select array_agg(n.nspname || '.' || p.proname order by n.nspname, p.proname)
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    join pg_language l on l.oid = p.prolang
    where l.lanname in ('sql', 'plpgsql')
      and p.prokind in ('f', 'p')
      and pg_get_functiondef(p.oid) ~* 'company_member_descriptions'
  ), '{}'::text[]),
  array_remove(array[
    'atum.company_member_description_write',
    'atum.company_people_roles_read',
    case when to_regprocedure('atum_private.company_channel_people_v2(uuid,uuid)') is not null
      then 'atum_private.company_channel_people_v2' end,
    'atum_private.company_description_json',
    'atum_private.company_description_member_cleanup',
    'atum_private.company_descriptions_erase_principal'
  ], null),
  'zero permission effect (catalogue): only description read/write/cleanup/erase and roster-v2 functions reference company_member_descriptions'
);

-- ── 3. Synthetic Team Space fixture (Red & Blue; owner, admin, mgr, member, outsider, suspended) ─

select set_config('p3.issuer', 'https://auth.atumplatform.com/', true);
select
  (atum.matrix_resolve_principal(current_setting('p3.issuer'), 'Owner0636')->>'principal') as owner_id,
  (atum.matrix_resolve_principal(current_setting('p3.issuer'), 'Admin0636')->>'principal') as admin_id,
  (atum.matrix_resolve_principal(current_setting('p3.issuer'), 'Manager0636')->>'principal') as mgr_id,
  (atum.matrix_resolve_principal(current_setting('p3.issuer'), 'MemberA0636')->>'principal') as member_a,
  (atum.matrix_resolve_principal(current_setting('p3.issuer'), 'MemberC0636')->>'principal') as member_c,
  (atum.matrix_resolve_principal(current_setting('p3.issuer'), 'Outsider0636')->>'principal') as outsider_id,
  (atum.matrix_resolve_principal(current_setting('p3.issuer'), 'Susp0636')->>'principal') as susp_id
\gset

with orgs as (
  insert into atum.principals(kind) values ('organization'), ('organization') returning id
), numbered as (
  select id, row_number() over (order by id) as rn from orgs
)
select
  max(case when rn = 1 then id::text end) as red_co,
  max(case when rn = 2 then id::text end) as blue_co
from numbered \gset

insert into atum_private.company_workspaces(principal, issuer, display_name, owner, created_by)
values
  (:'red_co', current_setting('p3.issuer'), 'Red Space 0636', :'owner_id', :'owner_id'),
  (:'blue_co', current_setting('p3.issuer'), 'Blue Space 0636', :'outsider_id', :'outsider_id');

insert into atum_private.company_memberships(company, member, role, state, invited_by, accepted_at)
values
  (:'red_co', :'owner_id', 'admin', 'active', :'owner_id', now()),
  (:'red_co', :'admin_id', 'admin', 'active', :'owner_id', now()),
  (:'red_co', :'mgr_id', 'member', 'active', :'owner_id', now()),
  (:'red_co', :'member_a', 'member', 'active', :'owner_id', now()),
  (:'red_co', :'member_c', 'member', 'active', :'owner_id', now()),
  (:'red_co', :'susp_id', 'member', 'active', :'owner_id', now()),
  (:'blue_co', :'outsider_id', 'admin', 'active', :'outsider_id', now());

select
  atum_private.company_member_ref(:'red_co', :'owner_id') as ref_owner,
  atum_private.company_member_ref(:'red_co', :'admin_id') as ref_admin,
  atum_private.company_member_ref(:'red_co', :'mgr_id') as ref_mgr,
  atum_private.company_member_ref(:'red_co', :'member_a') as ref_a,
  atum_private.company_member_ref(:'red_co', :'member_c') as ref_c,
  atum_private.company_member_ref(:'red_co', :'susp_id') as ref_susp,
  atum_private.company_member_ref(:'blue_co', :'outsider_id') as ref_blue_outsider
\gset

update atum.principals set state = 'suspended' where id = :'susp_id';

with channels as (
  insert into atum_private.company_channels(company, display_name, visibility, bot_audience_tier, state, created_by)
  select :'red_co'::uuid, name, vis, tier, 'active', :'owner_id'::uuid
  from (values
    ('general', 'public', 'members'),
    ('secret_ops', 'private', 'members')
  ) c(name, vis, tier)
  returning id, display_name
)
select
  max(case when display_name = 'general' then id::text end) as ch_public,
  max(case when display_name = 'secret_ops' then id::text end) as ch_private
from channels \gset

-- Admit owner, admin, mgr, member_a to public general; admit ONLY owner, admin, mgr to private secret_ops (NOT member_a or member_c!).
insert into atum_private.company_channel_admissions(company, channel, member, membership_epoch, generation, state)
values
  (:'red_co', :'ch_public', :'owner_id', 1, 1, 'active'),
  (:'red_co', :'ch_public', :'admin_id', 1, 1, 'active'),
  (:'red_co', :'ch_public', :'mgr_id', 1, 1, 'active'),
  (:'red_co', :'ch_public', :'member_a', 1, 1, 'active'),
  (:'red_co', :'ch_public', :'member_c', 1, 1, 'active'),
  (:'red_co', :'ch_private', :'owner_id', 1, 1, 'active'),
  (:'red_co', :'ch_private', :'admin_id', 1, 1, 'active'),
  (:'red_co', :'ch_private', :'mgr_id', 1, 1, 'active')
on conflict (company, channel, member) do nothing;

-- ── 4. Initial read, auth boundaries, and zero-leak wire shape ───────────────

select atum.company_people_roles_read(:'member_a', :'red_co') as init_read \gset
select is(:'init_read'::jsonb->>'outcome', 'ok', 'active member can read people-roles');
select is(:'init_read'::jsonb#>>'{viewer,memberRef}', :'ref_a', 'viewer carries caller memberRef');
select is(:'init_read'::jsonb#>>'{viewer,role}', 'member', 'viewer carries caller role');
select ok(:'init_read'::jsonb->>'snapshotDigest' ~ '^[a-f0-9]{64}$', 'snapshotDigest is 64-char sha256 hex');
select is(jsonb_array_length(:'init_read'::jsonb->'people'), 5, 'people excludes suspended member and includes 5 active humans');
select ok(
  not exists (
    select 1
    from jsonb_array_elements(:'init_read'::jsonb->'people') p
    where p ?| array['principal', 'principalId', 'member', 'set_by', 'setBy', 'handle', 'displayName', 'admissionEpoch']
  ),
  'people payload leaks no principal UUID, handle, set_by, or admission_epoch'
);
select is(
  (select (p->>'descriptionRevision')::bigint from jsonb_array_elements(:'init_read'::jsonb->'people') p where p->>'memberRef' = :'ref_a'),
  0::bigint,
  'undescribed member starts at descriptionRevision 0'
);

-- Non-member denied on read and write; ordinary member denied on write.
select ok(
  (select p.provolatile = 's'
   from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'atum' and p.proname = 'company_people_roles_read'),
  'Sol R1 P1 #2: company_people_roles_read is STABLE single-snapshot SQL'
);
select throws_ok(
  format('select atum.company_people_roles_read(%L, %L)', :'outsider_id', :'red_co'),
  '42501', 'matrix_denied', 'non-member denied on people-roles read'
);
select throws_ok(
  format('select atum.company_member_description_write(%L, %L, %L, 0, %L)', :'outsider_id', :'red_co', :'ref_a', '{"title":"Nope"}'),
  'P0001', 'matrix_denied', 'non-member denied on description write'
);
select throws_ok(
  format('select atum.company_member_description_write(%L, %L, %L, 0, %L)', :'member_a', :'red_co', :'ref_a', '{"title":"SelfPromote"}'),
  'P0001', 'matrix_denied', 'ordinary member denied on description write'
);

-- ── 5. Zero permission effect (Way 2: behavior test before & after write) ────

select
  atum.company_effective_tier(:'red_co', :'member_a', null) as tier_co_before,
  atum.company_effective_tier(:'red_co', :'member_a', :'ch_public') as tier_pub_before,
  atum_private.company_role_v13(:'member_a', :'red_co') as role_before,
  atum_private.company_channel_audience(:'member_a', :'red_co', :'ch_public') as aud_pub_before,
  atum_private.company_channel_audience(:'member_a', :'red_co', :'ch_private') as aud_priv_before
\gset

-- Admin sets member_a title to 'Owner' and reportsTo = owner, and mgr_id title = 'Engineering manager'.
select atum.company_member_description_write(
  :'admin_id', :'red_co', :'ref_mgr', 0,
  '{"title":"Engineering manager"}'::jsonb
) as write_mgr_1 \gset
select is(:'write_mgr_1'::jsonb->>'outcome', 'ok', 'admin can set manager title at expectedRevision 0');
select is((:'write_mgr_1'::jsonb#>>'{description,descriptionRevision}')::bigint, 1::bigint, 'first write sets descriptionRevision to 1');
select is(:'write_mgr_1'::jsonb#>>'{description,title}', 'Engineering manager', 'title stored verbatim');
select ok(:'write_mgr_1'::jsonb#>'{description,reportsTo}' = 'null'::jsonb, 'omitted reportsTo defaults to null');
select is(
  (select set_by from atum_private.company_member_descriptions where company = :'red_co' and member = :'mgr_id'),
  :'admin_id'::uuid,
  'set_by records server-verified actor principal'
);

select atum.company_member_description_write(
  :'owner_id', :'red_co', :'ref_a', 0,
  jsonb_build_object('title', 'Owner', 'reportsTo', :'ref_mgr')
) as write_a_1 \gset
select is(:'write_a_1'::jsonb->>'outcome', 'ok', 'owner can set title and reportsTo');
select is(:'write_a_1'::jsonb#>>'{description,reportsTo}', :'ref_mgr', 'reportsTo resolves to active human memberRef');

select is(atum.company_effective_tier(:'red_co', :'member_a', null), :'tier_co_before',
  'zero permission effect (behavior): company_effective_tier(company) unchanged after setting title & manager');
select is(atum.company_effective_tier(:'red_co', :'member_a', :'ch_public'), :'tier_pub_before',
  'zero permission effect (behavior): company_effective_tier(channel) unchanged after setting title & manager');
select is(atum_private.company_role_v13(:'member_a', :'red_co'), :'role_before',
  'zero permission effect (behavior): company_role_v13 unchanged after setting title & manager');
select is(atum_private.company_channel_audience(:'member_a', :'red_co', :'ch_public'), :'aud_pub_before'::boolean,
  'zero permission effect (behavior): public channel audience unchanged after setting title & manager');
select is(atum_private.company_channel_audience(:'member_a', :'red_co', :'ch_private'), :'aud_priv_before'::boolean,
  'zero permission effect (behavior): private channel audience unchanged after setting title & manager');
select throws_ok(
  format('select atum.company_member_description_write(%L, %L, %L, 1, %L)', :'member_a', :'red_co', :'ref_mgr', '{"title":"Hack"}'),
  'P0001', 'matrix_denied', 'member titled Owner still cannot write descriptions'
);

-- ── 6. CAS conflicts, validation, clear-to-null without row deletion, trigger guard ─

-- Repeating applied edit at expectedRevision 0 returns typed 409 conflict with current.
select atum.company_member_description_write(
  :'owner_id', :'red_co', :'ref_a', 0,
  jsonb_build_object('title', 'Owner', 'reportsTo', :'ref_mgr')
) as conflict_a \gset
select is(:'conflict_a'::jsonb->>'outcome', 'conflict', 'repeat of applied edit returns typed conflict');
select is(:'conflict_a'::jsonb->>'scope', 'description', 'conflict carries scope=description');
select is((:'conflict_a'::jsonb#>>'{current,descriptionRevision}')::bigint, 1::bigint, 'conflict carries current descriptionRevision 1');
select is(:'conflict_a'::jsonb#>>'{current,title}', 'Owner', 'conflict carries current title');
select is(:'conflict_a'::jsonb#>>'{current,reportsTo}', :'ref_mgr', 'conflict carries current reportsTo');

-- Stale CAS against never-described member returns conflict with current at descriptionRevision 0.
select atum.company_member_description_write(
  :'owner_id', :'red_co', :'ref_c', 3,
  '{"title":"StaleNew"}'::jsonb
) as conflict_c \gset
select is(:'conflict_c'::jsonb->>'outcome', 'conflict', 'stale write on undescribed member returns conflict');
select is((:'conflict_c'::jsonb#>>'{current,descriptionRevision}')::bigint, 0::bigint, 'undescribed conflict current has descriptionRevision 0');
select ok(:'conflict_c'::jsonb#>'{current,title}' = 'null'::jsonb, 'undescribed conflict current has null title');

-- Validation: self-manager, unknown/suspended/cross-company reportsTo, bad titles, unknown target.
select throws_ok(
  format('select atum.company_member_description_write(%L, %L, %L, 1, %L)', :'admin_id', :'red_co', :'ref_a', jsonb_build_object('reportsTo', :'ref_a')::text),
  '22023', 'matrix_invalid', 'self-manager rejected'
);
select throws_ok(
  format('select atum.company_member_description_write(%L, %L, %L, 1, %L)', :'admin_id', :'red_co', :'ref_a', jsonb_build_object('reportsTo', :'ref_susp')::text),
  '22023', 'matrix_invalid', 'suspended human reportsTo rejected'
);
select throws_ok(
  format('select atum.company_member_description_write(%L, %L, %L, 1, %L)', :'admin_id', :'red_co', :'ref_a', jsonb_build_object('reportsTo', :'ref_blue_outsider')::text),
  '22023', 'matrix_invalid', 'other-company reportsTo rejected'
);
select throws_ok(
  format('select atum.company_member_description_write(%L, %L, %L, 1, %L)', :'admin_id', :'red_co', :'ref_a', jsonb_build_object('title', U&'Bi\0300nh')::text),
  '22023', 'matrix_invalid', 'decomposed NFD title rejected'
);
select throws_ok(
  format('select atum.company_member_description_write(%L, %L, %L, 1, %L)', :'admin_id', :'red_co', :'ref_a', '{"title":" Untrimmed "}'),
  '22023', 'matrix_invalid', 'untrimmed title rejected'
);
select throws_ok(
  format('select atum.company_member_description_write(%L, %L, %L, 1, %L)', :'admin_id', :'red_co', :'ref_a', jsonb_build_object('title', E'Line\nBreak')::text),
  '22023', 'matrix_invalid', 'control character in title rejected'
);
select throws_ok(
  format('select atum.company_member_description_write(%L, %L, %L, 1, %L)', :'admin_id', :'red_co', :'ref_a', jsonb_build_object('title', U&'Bi\202Edi')::text),
  '22023', 'matrix_invalid', 'bidi override in title rejected'
);
select throws_ok(
  format('select atum.company_member_description_write(%L, %L, %L, 1, %L)', :'admin_id', :'red_co', :'ref_a', jsonb_build_object('title', repeat(U&'\+01F600', 161))::text),
  '22023', 'matrix_invalid', '161-code-point title rejected'
);
select is(
  atum.company_member_description_write(:'admin_id', :'red_co', :'ref_susp', 0, '{"title":"Ghost"}'::jsonb),
  '{"outcome":"not_found"}'::jsonb,
  'suspended target memberRef returns not_found'
);

-- Clear-to-null keeps row and advances revision (1 -> 2), then write again (2 -> 3).
select atum.company_member_description_write(
  :'admin_id', :'red_co', :'ref_a', 1,
  '{"title":null,"reportsTo":null}'::jsonb
) as cleared_a \gset
select is(:'cleared_a'::jsonb->>'outcome', 'ok', 'clear-to-null succeeds');
select is((:'cleared_a'::jsonb#>>'{description,descriptionRevision}')::bigint, 2::bigint, 'clear-to-null advances revision 1 -> 2');
select is(
  (select count(*) from atum_private.company_member_descriptions where company = :'red_co' and member = :'member_a'),
  1::bigint,
  'clear-to-null never deletes the row'
);
select atum.company_member_description_write(
  :'admin_id', :'red_co', :'ref_a', 2,
  jsonb_build_object('title', U&'K\1EF9 s\01B0 ch\00EDnh', 'reportsTo', :'ref_mgr')
) as write_a_3 \gset
select is((:'write_a_3'::jsonb#>>'{description,descriptionRevision}')::bigint, 3::bigint, 'subsequent write advances revision 2 -> 3');

-- Guard trigger blocks company/member mutation and forces monotonic revision.
select throws_ok(
  format('update atum_private.company_member_descriptions set member = %L where company = %L and member = %L', :'member_c', :'red_co', :'member_a'),
  '22023', 'matrix_invalid', 'guard trigger blocks member primary key mutation'
);
savepoint guard_rev_check;
update atum_private.company_member_descriptions set revision = 999, title = 'Forced' where company = :'red_co' and member = :'member_a';
select is(
  (select revision from atum_private.company_member_descriptions where company = :'red_co' and member = :'member_a'),
  4::bigint,
  'guard trigger forces revision = old.revision + 1 even when caller sets 999'
);
rollback to savepoint guard_rev_check;

-- ── 7. snapshotDigest sensitivity & private-channel lead hiding ──────────────

-- Capture digests for member_a (NOT in ch_private) and admin_id (IN ch_private).
select (atum.company_people_roles_read(:'member_a', :'red_co')->>'snapshotDigest') as digest_a_0 \gset
select (atum.company_people_roles_read(:'admin_id', :'red_co')->>'snapshotDigest') as digest_admin_0 \gset

-- Set mgr_id as lead of PRIVATE channel ch_private (which member_a CANNOT see).
select atum.company_channel_lead_set(:'owner_id', :'red_co', :'ch_private', :'mgr_id', 0);

select atum.company_people_roles_read(:'member_a', :'red_co') as read_a_after_priv_lead \gset
select atum.company_people_roles_read(:'admin_id', :'red_co') as read_admin_after_priv_lead \gset

select is(
  (select p->'channelLeadOf' from jsonb_array_elements(:'read_a_after_priv_lead'::jsonb->'people') p where p->>'memberRef' = :'ref_mgr'),
  '[]'::jsonb,
  'private channel lead is hidden from non-admitted viewer'
);
select is(
  :'read_a_after_priv_lead'::jsonb->>'snapshotDigest',
  :'digest_a_0',
  'private channel lead change does NOT alter snapshotDigest of non-admitted viewer'
);
select is(
  (select p#>>'{channelLeadOf,0,channelId}' from jsonb_array_elements(:'read_admin_after_priv_lead'::jsonb->'people') p where p->>'memberRef' = :'ref_mgr'),
  :'ch_private',
  'private channel lead IS visible to admitted viewer'
);
select isnt(
  :'read_admin_after_priv_lead'::jsonb->>'snapshotDigest',
  :'digest_admin_0',
  'private channel lead change updates snapshotDigest for admitted viewer'
);

-- Set mgr_id as lead of PUBLIC channel ch_public -> visible to member_a -> digest changes!
select atum.company_channel_lead_set(:'owner_id', :'red_co', :'ch_public', :'mgr_id', 0);
select atum.company_people_roles_read(:'member_a', :'red_co') as read_a_after_pub_lead \gset
select is(
  (select p#>>'{channelLeadOf,0,channelId}' from jsonb_array_elements(:'read_a_after_pub_lead'::jsonb->'people') p where p->>'memberRef' = :'ref_mgr'),
  :'ch_public',
  'public channel lead is visible to member_a'
);
select isnt(
  :'read_a_after_pub_lead'::jsonb->>'snapshotDigest',
  :'digest_a_0',
  'visible channel lead change updates snapshotDigest'
);
select (:'read_a_after_pub_lead'::jsonb->>'snapshotDigest') as digest_a_1 \gset

-- Title change updates snapshotDigest.
select atum.company_member_description_write(:'admin_id', :'red_co', :'ref_c', 0, '{"title":"Designer"}'::jsonb);
select (atum.company_people_roles_read(:'member_a', :'red_co')->>'snapshotDigest') as digest_a_2 \gset
select isnt(:'digest_a_2'::text, :'digest_a_1'::text, 'title change updates snapshotDigest');

-- Reporting edge (manager) change updates snapshotDigest.
select atum.company_member_description_write(:'admin_id', :'red_co', :'ref_c', 1, jsonb_build_object('reportsTo', :'ref_mgr'));
select (atum.company_people_roles_read(:'member_a', :'red_co')->>'snapshotDigest') as digest_a_3 \gset
select isnt(:'digest_a_3'::text, :'digest_a_2'::text, 'manager change updates snapshotDigest');

-- Role change updates snapshotDigest.
update atum_private.company_memberships set role = 'admin' where company = :'red_co' and member = :'member_c';
select (atum.company_people_roles_read(:'member_a', :'red_co')->>'snapshotDigest') as digest_a_4 \gset
select isnt(:'digest_a_4'::text, :'digest_a_3'::text, 'role change updates snapshotDigest');

-- ── 8. Member leave, manager leave (keeps report title!), and rejoin monotonicity ─

-- Right now:
--   mgr_id: title='Engineering manager', manager=null, revision=1
--   member_a: title='Kỹ sư chính', manager=mgr_id, revision=3
--   member_c: title='Designer', manager=mgr_id, revision=2

-- Manager leaves active membership -> mgr_id cleared & revision 1 -> 2 (row kept);
-- member_a & member_c have manager -> null, revisions 3 -> 4 & 2 -> 3, titles KEPT!
update atum_private.company_memberships
set state = 'removed'
where company = :'red_co' and member = :'mgr_id';

select is(
  (select count(*) from atum_private.company_member_descriptions where company = :'red_co' and member = :'mgr_id'),
  1::bigint,
  'departing manager row stays so revision never resets'
);
select is(
  (select coalesce(title, '<null>') || '/' || coalesce(manager::text, '<null>') || '/' || revision::text
   from atum_private.company_member_descriptions where company = :'red_co' and member = :'mgr_id'),
  '<null>/<null>/2',
  'departing member clears title & manager and bumps revision 1 -> 2'
);
select is(
  (select title || '/' || coalesce(manager::text, '<null>') || '/' || revision::text
   from atum_private.company_member_descriptions where company = :'red_co' and member = :'member_a'),
  U&'K\1EF9 s\01B0 ch\00EDnh/<null>/4',
  'manager leave clears report_a manager, bumps revision 3 -> 4, and KEEPS report_a title'
);
select is(
  (select title || '/' || coalesce(manager::text, '<null>') || '/' || revision::text
   from atum_private.company_member_descriptions where company = :'red_co' and member = :'member_c'),
  'Designer/<null>/3',
  'manager leave clears report_c manager, bumps revision 2 -> 3, and KEEPS report_c title'
);

-- Sol R1 P1 #2 regression: removed member is denied on single-snapshot people-roles read.
select throws_ok(
  format('select atum.company_people_roles_read(%L, %L)', :'mgr_id', :'red_co'),
  '42501', 'matrix_denied',
  'Sol R1 P1 #2: removed member denied on single-snapshot people-roles read'
);

-- Sol R1 P1 #1 regression: replaying original PATCH after manager leaves returns 409 conflict
-- with current (cleared reportsTo = null & advanced descriptionRevision 4), NOT 400 matrix_invalid.
select atum.company_member_description_write(
  :'admin_id', :'red_co', :'ref_a', 2,
  jsonb_build_object('title', U&'K\1EF9 s\01B0 ch\00EDnh', 'reportsTo', :'ref_mgr')
) as replay_after_mgr_leave \gset
select is(:'replay_after_mgr_leave'::jsonb->>'outcome', 'conflict',
  'Sol R1 P1 #1: replay of PATCH naming departed manager returns conflict (not matrix_invalid)');
select is(:'replay_after_mgr_leave'::jsonb->>'scope', 'description',
  'Sol R1 P1 #1: replay conflict carries scope=description');
select ok(:'replay_after_mgr_leave'::jsonb#>'{current,reportsTo}' = 'null'::jsonb,
  'Sol R1 P1 #1: replay conflict current shows cleared reportsTo=null');
select is((:'replay_after_mgr_leave'::jsonb#>>'{current,descriptionRevision}')::bigint, 4::bigint,
  'Sol R1 P1 #1: replay conflict current carries advanced descriptionRevision 4');
select is(:'replay_after_mgr_leave'::jsonb#>>'{current,title}', U&'K\1EF9 s\01B0 ch\00EDnh',
  'Sol R1 P1 #1: replay conflict current preserves report title');
select throws_ok(
  format('select atum.company_member_description_write(%L, %L, %L, 4, %L)', :'admin_id', :'red_co', :'ref_a', jsonb_build_object('reportsTo', :'ref_mgr')::text),
  '22023', 'matrix_invalid',
  'Sol R1 P1 #1: fresh PATCH at current revision 4 naming departed manager still raises matrix_invalid'
);

-- Manager rejoins with new admission_epoch -> descriptionRevision stays 2 (monotonic!), never resets to 0 or 1.
update atum_private.company_memberships
set state = 'active', admission_epoch = admission_epoch + 1, accepted_at = now()
where company = :'red_co' and member = :'mgr_id';

select is(
  (select (p->>'descriptionRevision')::bigint
   from jsonb_array_elements(atum.company_people_roles_read(:'member_a', :'red_co')->'people') p
   where p->>'memberRef' = :'ref_mgr'),
  2::bigint,
  'rejoined member preserves monotonic descriptionRevision 2'
);
select is(
  atum.company_member_description_write(:'admin_id', :'red_co', :'ref_mgr', 0, '{"title":"Returning Lead"}'::jsonb)->>'outcome',
  'conflict',
  'rejoined member rejects reset expectedRevision=0 with conflict'
);
select is(
  (atum.company_member_description_write(:'admin_id', :'red_co', :'ref_mgr', 2, '{"title":"Returning Lead"}'::jsonb)#>>'{description,descriptionRevision}')::bigint,
  3::bigint,
  'rejoined member accepts expectedRevision=2 and advances to 3'
);

-- ── 9. S10 erasure (direct helper on active manager + real 0573 S10 erasure) ─

-- Direct helper proof: re-point member_a -> mgr_id (set_by = admin_id), then test erase helper
-- inside a savepoint when mgr_id is still referenced as manager & set_by.
select atum.company_member_description_write(
  :'admin_id', :'red_co', :'ref_a', 4,
  jsonb_build_object('reportsTo', :'ref_mgr')
);
savepoint direct_s10_mgr_check;
select atum_private.company_descriptions_erase_principal(:'mgr_id');
select is(
  (select count(*) from atum_private.company_member_descriptions where member = :'mgr_id'),
  0::bigint,
  'S10 helper deletes rows where member = p_principal'
);
select is(
  (select title || '/' || coalesce(manager::text, '<null>') || '/' || revision::text
   from atum_private.company_member_descriptions where company = :'red_co' and member = :'member_a'),
  U&'K\1EF9 s\01B0 ch\00EDnh/<null>/6',
  'S10 helper clears manager = null, bumps revision 5 -> 6, and preserves report title'
);
rollback to savepoint direct_s10_mgr_check;

-- Real 0573 S10 erasure of admin_id (who authored member_c's description via set_by and holds own description row).
select atum.company_member_description_write(:'owner_id', :'red_co', :'ref_admin', 0, '{"title":"Ops Admin"}'::jsonb);
-- Depart company before S10 (0573:908-910 refuses active memberships).
update atum_private.company_memberships set state = 'removed' where company = :'red_co' and member = :'admin_id';
select is(
  (select count(*) from atum_private.company_member_descriptions where company = :'red_co' and member = :'admin_id'),
  1::bigint,
  'departed admin still has retained monotonic row before S10'
);
select is(
  (select set_by from atum_private.company_member_descriptions where company = :'red_co' and member = :'member_c'),
  :'admin_id'::uuid,
  'surviving member_c row has set_by = departing admin_id before S10'
);

create function pg_temp.prepare_erasure_0636(p_id uuid, p_subject text, p_token text) returns uuid
language plpgsql as $$
declare req uuid := gen_random_uuid(); prep jsonb;
begin
  insert into atum_private.account_deletion_requests(
    id, principal, idempotency_key, body_digest, recovery_bearer_hash,
    status_token_hash, mas_subject, completes_by, apple_code_presented
  )
  values (
    req, p_id, gen_random_uuid()::text, repeat('1', 64), md5(req::text) || md5(p_id::text),
    p_token, p_subject, clock_timestamp() + interval '29 days', false
  );
  update atum.principals set state = 'deleting' where id = p_id;
  perform atum.account_deletion_confirm_lock(req, p_token);
  insert into atum_private.account_deletion_steps(request, system, ordinal, state)
    select req, s, o, case when s = 'principal' then 'running' else 'done' end
    from unnest(array[
      'turns_and_cloud','apps_and_agents','drive','knowledge','storage',
      'commerce','apple_and_google','matrix','telemetry','principal'
    ]) with ordinality t(s, o);
  prep := atum_private.account_deletion_operator_prepare(req, 'ops.people_roles.test');
  perform atum_private.account_deletion_operator_shutdown(
    req, 'ops.people_roles.test', prep,
    '{"drained":true,"stopped":true,"credentialsRevoked":true,"storageFenced":true,"workspaceReconciled":true}'
  );
  return req;
end $$;

select pg_temp.prepare_erasure_0636(:'admin_id', 'Admin0636', repeat('8', 64)) as admin_erase_req \gset

set local session authorization account_deletion_verifier;
select atum_private.account_deletion_attest_legacy(:'admin_erase_req', :'admin_id', null, null, repeat('d', 64));
reset session authorization;
set local session authorization account_deletion_operator;
select atum_private.account_deletion_operator_legacy(:'admin_erase_req', 'ops.people_roles.test', null, null);
reset session authorization;

select lives_ok(
  format('select atum_private.account_deletion_erase_principal(%L, %L, %L)', :'admin_erase_req', :'admin_id', 'ops.people_roles.test'),
  'S10 account_deletion_erase_principal executes deployed 0636 company_descriptions_erase_principal hook cleanly'
);

select is(
  (select count(*) from atum_private.company_member_descriptions where member = :'admin_id' or manager = :'admin_id' or set_by = :'admin_id'),
  0::bigint,
  'S10 leaves zero references to erased principal across member, manager, and set_by'
);
select is(
  (select title || '/' || coalesce(set_by::text, '<null>') || '/' || revision::text
   from atum_private.company_member_descriptions where company = :'red_co' and member = :'member_c'),
  'Designer/<null>/3',
  'S10 clears set_by on surviving member_c row without erasing title or spuriously bumping revision'
);

select * from finish();
rollback;
