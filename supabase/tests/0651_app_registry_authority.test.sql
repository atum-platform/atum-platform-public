-- 0651: database-backed app registry authority (Plug-and-Play Wave B, Slice B1).
-- 100% self-contained in begin; ... rollback;. It creates its own apps, versions and
-- logins and assumes nothing about Moon/Andy pins or Bot API rows left by earlier suites.
--
-- Runs as a superuser (CI: supabase_admin; see the case list in .github/workflows/ci.yml):
-- the attribution test creates two logins and switches the session to each.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(214);

\set acme '65100000-0000-4000-8000-0000000000a1'
\set acme_draft '65100000-0000-4000-8000-0000000000a2'
\set acme_v1 '65100000-0000-4000-8000-0000000000a3'
\set acme_v2 '65100000-0000-4000-8000-0000000000a4'
\set live '65100000-0000-4000-8000-0000000000b1'
\set live_v1 '65100000-0000-4000-8000-0000000000b2'
\set live_v2 '65100000-0000-4000-8000-0000000000b3'
\set moon '00000000-0000-4000-8000-000000000002'
\set moon_v '65100000-0000-4000-8000-0000000000c2'
\set ap1 '65100000-0000-4000-8000-000000000101'
\set ap2 '65100000-0000-4000-8000-000000000102'
\set ap3 '65100000-0000-4000-8000-000000000103'
\set ap4 '65100000-0000-4000-8000-000000000104'
\set ap_live '65100000-0000-4000-8000-000000000105'
\set ap_one '65100000-0000-4000-8000-000000000106'
\set ap_two '65100000-0000-4000-8000-000000000107'
\set op1 '65100000-0000-4000-8000-000000000201'
\set op2 '65100000-0000-4000-8000-000000000202'
\set op3 '65100000-0000-4000-8000-000000000203'
\set op_live '65100000-0000-4000-8000-000000000205'
\set op_receipt '65100000-0000-4000-8000-000000000210'
\set op_withdraw_a '65100000-0000-4000-8000-000000000211'
\set op_withdraw_b '65100000-0000-4000-8000-000000000212'
\set op_revoke '65100000-0000-4000-8000-000000000213'
\set op_icon '65100000-0000-4000-8000-000000000220'
\set op_look '65100000-0000-4000-8000-000000000230'
\set op_look_null '65100000-0000-4000-8000-000000000231'
\set pack_acme '65100000-0000-4000-8000-000000000301'
\set pack_live '65100000-0000-4000-8000-000000000302'
\set sig 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'

-- 1. Role, tables and the denial matrix ---------------------------------------------------------
select is((select rolcanlogin::text || ',' || rolinherit::text || ',' || rolsuper::text
           from pg_roles where rolname = 'atum_app_registry_authority'),
  'false,false,false', 'authority role is NOLOGIN NOINHERIT and not a superuser');
-- Named platform roles only: operator logins are granted the role on purpose (B5), and a
-- non-superuser migration owner keeps the ADMIN-only self-grant PostgreSQL 16+ gives a
-- role's creator, which can neither SET ROLE to it nor inherit from it.
select is((select coalesce(string_agg(r.rolname, ',' order by r.rolname), 'none') from pg_roles r
           where r.rolname in ('anon', 'authenticated', 'service_role', 'authenticator', 'ledger_service',
             'atum_drive_ingress', 'atum_execution_request_authority', 'atum_lifecycle_signing_authority')
             and pg_has_role(r.oid, 'atum_app_registry_authority', 'MEMBER')),
  'none', 'no client, service or other authority role, service_role included, is a member of the authority role');
select ok(has_schema_privilege('atum_app_registry_authority', 'atum', 'usage')
    and not has_schema_privilege('atum_app_registry_authority', 'atum_private', 'usage')
    and not has_schema_privilege('atum_app_registry_authority', 'atum', 'create'),
  'authority role holds schema USAGE on atum only');

create temporary table registry_tables(name text primary key, insert_only boolean not null);
insert into registry_tables values
  ('app_registration_documents', true), ('app_registration_approvals', true),
  ('app_registration_approval_withdrawals', true), ('app_attestation_evidence', true),
  ('app_promotion_records', true), ('app_registry_actions', true),
  ('app_agent_sources', false), ('app_catalog_placeholders', false);

select is((select count(*)::integer from registry_tables t join pg_class c
             on c.oid = ('atum_private.' || t.name)::regclass where c.relrowsecurity),
  8, 'row security is enabled on all eight registry tables');
select is((select count(*)::integer from registry_tables t join pg_policy p
             on p.polrelid = ('atum_private.' || t.name)::regclass),
  0, 'no registry table has a policy: row security alone grants nothing');
select is((select coalesce(string_agg(r || ':' || t.name || ':' || p, ', '), 'none')
           from registry_tables t
           cross join unnest(array['anon','authenticated','service_role','ledger_service',
             'atum_drive_ingress','atum_app_registry_authority']) r
           cross join unnest(array['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER']) p
           where has_table_privilege(r, 'atum_private.' || t.name, p)),
  'none', 'client, service, unrelated and authority roles hold no privilege on any registry table');
select is((select count(*)::integer from registry_tables t
           join pg_class c on c.oid = ('atum_private.' || t.name)::regclass
           cross join lateral aclexplode(c.relacl) a where a.grantee <> c.relowner),
  0, 'no non-owner has a direct grant on any registry table');

create temporary table registry_functions(signature text primary key, grantee text not null);
insert into registry_functions values
  ('atum.app_registry_resolve(text)', 'service_role'),
  ('atum.app_registry_active()', 'service_role'),
  ('atum.look_assets_exist(text[])', 'service_role'),
  ('atum.app_agent_sources_read()', 'service_role'),
  ('atum.app_catalog_placeholders_read()', 'service_role'),
  ('atum.app_registry_reserve(text,uuid,text,text)', 'atum_app_registry_authority'),
  ('atum.app_registry_document_put(text,uuid,text,text)', 'atum_app_registry_authority'),
  ('atum.app_registry_document_get(text)', 'atum_app_registry_authority'),
  ('atum.app_registry_draft_put(text,uuid,jsonb)', 'atum_app_registry_authority'),
  ('atum.app_registry_version_read(uuid)', 'atum_app_registry_authority'),
  ('atum.app_attestation_evidence_put(text,uuid,text,text)', 'atum_app_registry_authority'),
  ('atum.app_attestation_evidence_get(text)', 'atum_app_registry_authority'),
  ('atum.app_registry_approval_withdraw(text,uuid,uuid,text)', 'atum_app_registry_authority'),
  ('atum.app_icon_approve(text,uuid,uuid,jsonb)', 'atum_app_registry_authority'),
  ('atum.look_pack_restore(text,uuid,uuid,integer,integer)', 'atum_app_registry_authority'),
  ('atum.app_agent_sources_put(text,uuid,uuid,jsonb)', 'atum_app_registry_authority'),
  ('atum.app_catalog_placeholders_put(text,jsonb)', 'atum_app_registry_authority'),
  ('atum.app_promotion_record_append(text,uuid,text,uuid,text,jsonb)', 'atum_app_registry_authority'),
  ('atum.app_promotion_record_read(uuid)', 'atum_app_registry_authority'),
  ('atum.app_promotion_record_by_operation(uuid)', 'atum_app_registry_authority'),
  ('atum.app_registry_approval_bind(text,uuid,text,text)', 'executor'),
  ('atum.app_registry_approval_require_current(uuid,uuid,text)', 'executor'),
  ('atum_private.app_registry_insert_only()', 'private'),
  ('atum_private.app_promotion_unsigned_cannot_commit()', 'private'),
  ('atum_private.app_registry_label(text)', 'private'),
  ('atum_private.app_registry_sha256(text)', 'private'),
  ('atum_private.app_registry_json_string(jsonb,text)', 'private'),
  ('atum_private.app_registry_declarations(uuid,uuid)', 'private'),
  ('atum_private.app_registry_current_approval(uuid,uuid)', 'private'),
  ('atum_private.app_registry_projection(atum.apps)', 'private'),
  ('atum_private.app_registry_statement(text)', 'private'),
  ('atum_private.app_registry_require_not_revoked(uuid)', 'private');

select is((select count(*)::integer from pg_proc p
           where p.pronamespace in ('atum'::regnamespace, 'atum_private'::regnamespace)
             and (p.proname ~ '^app_(registry|registration|attestation|promotion|icon|agent_sources|catalog_placeholders)_'
               or p.proname in ('app_icon_approve','look_pack_restore','look_assets_exist'))
             and p.oid not in (select signature::regprocedure from registry_functions)),
  0, 'every registry function is in the grant matrix below');
-- The full denial matrix: each function is executable by exactly its grantee among the
-- client, service, unrelated-service and authority roles, and never by PUBLIC.
select is((select coalesce(string_agg(f.signature || ':' || r, ', '), 'none')
           from registry_functions f
           cross join unnest(array['anon','authenticated','service_role','ledger_service',
             'atum_drive_ingress','atum_app_registry_authority']) r
           where has_function_privilege(r, f.signature, 'execute') <> (r = f.grantee)),
  'none', 'each registry function is executable by exactly its one grantee and by no other role');
select is((select count(*)::integer from registry_functions f
           join pg_proc p on p.oid = f.signature::regprocedure
           cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
           where a.grantee <> p.proowner and (a.grantee = 0 or a.is_grantable
             or f.grantee in ('private','executor') or pg_get_userbyid(a.grantee) <> f.grantee)),
  0, 'no unexpected grantee or grant option on any registry function');
select is((select count(*)::integer from registry_functions f
           join pg_proc p on p.oid = f.signature::regprocedure
           where f.grantee <> 'private'
             and (not p.prosecdef or p.proconfig is distinct from array['search_path=""']
               or p.proowner in ('anon'::regrole, 'authenticated'::regrole, 'service_role'::regrole,
                 'atum_app_registry_authority'::regrole))),
  0, 'every entry point is SECURITY DEFINER with an empty search_path and a non-client owner');
select is((select count(*)::integer from registry_functions f
           join pg_proc p on p.oid = f.signature::regprocedure
           where p.proconfig is distinct from array['search_path=""']),
  0, 'every registry function, helpers included, pins an empty search_path');

set local role service_role;
select throws_ok(
  format($f$select atum.app_registry_approval_bind('pgtap operator', %L, '{}', %L)$f$, :'op1', :'sig'),
  '42501', null, 'service_role cannot bind an approval');
select throws_ok(
  format($f$select atum.app_registry_document_put('pgtap operator', %L, '{}')$f$, :'acme'),
  '42501', null, 'service_role cannot store a document');
select lives_ok($f$select atum.app_registry_resolve('b1-unknown-slug')$f$,
  'service_role can call the resolve read');
reset role;
set local role authenticated;
select throws_ok($f$select atum.app_registry_resolve('moon')$f$, '42501', null,
  'authenticated cannot read the registry');
select throws_ok($f$select atum.app_registry_active()$f$, '42501', null,
  'authenticated cannot list the registry');
reset role;
set local role anon;
select throws_ok($f$select atum.look_assets_exist(array[]::text[])$f$, '42501', null,
  'anon cannot read look asset publication');
reset role;

-- Even an accidental definer bridge cannot turn a service login into an operator.
create function pg_temp.b1_bridge() returns jsonb language sql security definer set search_path = '' as $$
  select atum.app_registry_reserve('pgtap operator', gen_random_uuid(), 'b1bridge', 'Bridge')
$$;
grant execute on function pg_temp.b1_bridge() to service_role;
set local session authorization service_role;
select throws_ok('select pg_temp.b1_bridge()', '42501', 'app_registry_operator_required',
  'a definer bridge cannot authorize the service session');
reset session authorization;

-- 2. Reservation --------------------------------------------------------------------------------
select is(atum.app_registry_reserve('pgtap operator', :'acme', 'acmeb1', 'Acme B1') - 'replayed',
  jsonb_build_object('app_id', :'acme', 'slug', 'acmeb1', 'status', 'disabled', 'active_version_id', null),
  'reserve creates the app row');
select is((select status || ',' || verification_tier || ',' || (active_version_id is null)::text
           from atum.apps where id = :'acme'),
  'disabled,unverified,true', 'a reserved app is disabled, unverified and unpinned');
select is(atum.app_registry_reserve('pgtap operator', :'acme', 'acmeb1', 'Acme B1') ->> 'replayed',
  'true', 'reserve is idempotent on identical input');
select throws_ok(
  format($f$select atum.app_registry_reserve('pgtap operator', %L, 'acmeb1', 'Another name')$f$, :'acme'),
  'PT409', 'refused:reservation_conflict', 'reserve conflicts when the same id carries other input');
select throws_ok(
  $f$select atum.app_registry_reserve('pgtap operator', gen_random_uuid(), 'acmeb1', 'Acme B1')$f$,
  'PT409', 'refused:reservation_conflict', 'reserve conflicts when the slug belongs to another app');
select throws_ok(
  $f$select atum.app_registry_reserve('pgtap operator', gen_random_uuid(), 'Bad-Slug', 'Acme B1')$f$,
  '22023', 'app_registry_invalid:reservation', 'reserve refuses a slug outside ^[a-z][a-z0-9]{1,62}$');
select throws_ok(
  $f$select atum.app_registry_reserve('x', gen_random_uuid(), 'acmeb2', 'Acme B2')$f$,
  '22023', 'app_registry_invalid:operator_label', 'a two-character operator label is refused');

-- 3. Documents and evidence: content addressing ---------------------------------------------------
select jsonb_build_object('appId', :'acme', 'specialist', jsonb_build_object('id', 'acmeb1'),
  'note', 'Xin chào từ Acme')::text as acme_doc \gset
select atum.app_registry_document_put('pgtap operator', :'acme', :'acme_doc') ->> 'manifest_digest' as acme_digest \gset
select is(:'acme_digest', encode(sha256(convert_to(:'acme_doc', 'UTF8')), 'hex'),
  'document_put addresses the document by the SHA-256 of its UTF-8 bytes');
select is((select authenticated_actor from atum_private.app_registration_documents
           where manifest_digest = :'acme_digest'),
  session_user::text, 'the document row records session_user as authenticated_actor');
select is(atum.app_registry_document_put('another label', :'acme', :'acme_doc') ->> 'replayed', 'true',
  'document_put is idempotent on the digest');
select is((select count(*)::integer || ',' || max(operator_label)
           from atum_private.app_registration_documents where app_id = :'acme'),
  '1,pgtap operator', 'a replayed document keeps its one original row');
select is(atum.app_registry_document_get(:'acme_digest') ->> 'document', :'acme_doc',
  'document_get returns the stored bytes');
select throws_ok(
  format($f$insert into atum_private.app_registration_documents(manifest_digest, app_id, document, authenticated_actor)
            values (%L, %L, %L, 'pgtap')$f$, repeat('0', 64), :'acme', :'acme_doc'),
  '23514', null, 'the content-address check refuses a document under a wrong digest');
select throws_ok(
  format($f$select atum.app_registry_document_put('pgtap operator', %L, %L, %L)$f$,
    :'acme', :'acme_doc' || ' ', :'acme_digest'),
  '22023', 'refused:document_digest_mismatch', 'one changed byte is refused against the reviewed digest');
select throws_ok(
  format($f$select atum.app_registry_document_put('pgtap operator', %L, %L)$f$, :'acme',
    (:'acme_doc'::jsonb || '{"agentSources":[]}')::text),
  '22023', 'refused:document_private_field', 'a document carrying agentSources is refused');
select throws_ok(
  format($f$select atum.app_registry_document_put(null, %L, %L)$f$, :'acme',
    jsonb_set(:'acme_doc'::jsonb, '{specialist,agentSources}', '[]')::text),
  '22023', 'refused:document_private_field', 'private fields cannot be nested in a public projection');
select throws_ok(
  format($f$select atum.app_registry_document_put('pgtap operator', %L, %L)$f$, :'acme',
    (:'acme_doc'::jsonb || jsonb_build_object('appId', :'live'))::text),
  '22023', 'refused:document_identity_mismatch', 'a document whose appId is another app is refused');
select throws_ok(
  format($f$select atum.app_registry_document_put('pgtap operator', %L, %L)$f$, :'acme',
    jsonb_set(:'acme_doc'::jsonb, '{specialist,id}', '"other"')::text),
  '22023', 'refused:document_identity_mismatch', 'a document whose specialist.id is another slug is refused');

select atum.app_attestation_evidence_put('pgtap operator', :'acme', '{"evidence":"acme v1"}') ->> 'evidence_digest' as acme_evidence \gset
select is(:'acme_evidence', encode(sha256(convert_to('{"evidence":"acme v1"}', 'UTF8')), 'hex'),
  'evidence_put addresses the record by its SHA-256');
select is(atum.app_attestation_evidence_get(:'acme_evidence') ->> 'record', '{"evidence":"acme v1"}',
  'evidence_get returns the stored record');
select throws_ok(
  format($f$insert into atum_private.app_attestation_evidence(evidence_digest, app_id, record, authenticated_actor)
            values (%L, %L, '{"evidence":"acme v1"}', 'pgtap')$f$, repeat('0', 64), :'acme'),
  '23514', null, 'the content-address check refuses evidence under a wrong digest');
select throws_ok(
  format($f$select atum.app_attestation_evidence_put('pgtap operator', %L, '{"evidence":"changed"}', %L)$f$,
    :'acme', :'acme_evidence'),
  '22023', 'refused:evidence_digest_mismatch', 'changed evidence bytes are refused against the cited digest');

-- 4. The source draft a first activation accepts --------------------------------------------------
select jsonb_build_object('id', :'acme_draft', 'version', '1.0.0-draft',
  'runtime_base_url', 'https://acme.example', 'manifest_digest', :'acme_digest',
  'config_digest', repeat('c', 64)) as acme_draft_spec \gset
select is(atum.app_registry_draft_put('pgtap operator', :'acme', :'acme_draft_spec'::jsonb) ->> 'replayed',
  'false', 'draft_put creates the draft');
-- The exact comparison of scripts/sql/app-promote-first-body.sql (source_draft, F-1).
select ok((select not (
    v.version is distinct from (:'acme_draft_spec'::jsonb ->> 'version')
    or v.runtime_kind is distinct from 'remote'
    or v.runtime_base_url is distinct from (:'acme_draft_spec'::jsonb ->> 'runtime_base_url')
    or v.protocol_version is distinct from 0
    or v.manifest_digest is distinct from (:'acme_draft_spec'::jsonb ->> 'manifest_digest')
    or v.config_digest is distinct from (:'acme_draft_spec'::jsonb ->> 'config_digest')
    or v.status is distinct from 'draft'
    or v.conformance_status is distinct from 'untested'
    or v.conformance_evidence_digest is not null
    or v.conformance_checked_at is not null
    or v.approved_at is not null
    or v.retired_at is not null
    or v.first_activated_at is not null)
  from atum.app_versions v where v.id = :'acme_draft' and v.app_id = :'acme'),
  'the draft is exactly the source draft the first-activation body accepts');
select is(atum.app_registry_draft_put('pgtap operator', :'acme', :'acme_draft_spec'::jsonb) ->> 'replayed',
  'true', 'draft_put is idempotent on identical input');
select throws_ok(
  format($f$select atum.app_registry_draft_put('pgtap operator', %L, %L::jsonb)$f$, :'acme',
    :'acme_draft_spec'::jsonb || jsonb_build_object('config_digest', repeat('9', 64))),
  'PT409', 'refused:draft_conflict', 'draft_put conflicts when the same id carries other input');
select throws_ok(
  format($f$select atum.app_registry_draft_put('pgtap operator', %L, %L::jsonb)$f$, :'acme',
    :'acme_draft_spec'::jsonb || jsonb_build_object('id', gen_random_uuid(), 'manifest_digest', repeat('9', 64),
      'version', '1.0.1-draft')),
  'P0002', 'refused:document_missing', 'draft_put refuses a digest with no stored document');
select is(atum.app_registry_version_read(:'acme_draft') #>> '{version,status}', 'draft',
  'version_read returns a version that is not active');

-- An active, pinned app with every declaration the resolver projects.
insert into atum.apps(id, slug, display_name, verification_tier)
values (:'live', 'liveb1', 'Live B1', 'verified');
select jsonb_build_object('appId', :'live', 'specialist', jsonb_build_object('id', 'liveb1'))::text as live_doc \gset
select atum.app_registry_document_put('pgtap operator', :'live', :'live_doc') ->> 'manifest_digest' as live_digest \gset
insert into atum.app_versions(id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
  manifest_digest, config_digest, status, conformance_status, conformance_evidence_digest)
values
  (:'live_v1', :'live', '1.0.0', 'remote', 'https://live.example', 0, :'live_digest', repeat('c', 64),
   'approved', 'passed', repeat('e', 64)),
  (:'live_v2', :'live', '1.1.0', 'remote', 'https://live.example', 0, :'live_digest', repeat('d', 64),
   'approved', 'passed', repeat('e', 64));
insert into atum.app_claim_return_uris(app_id, app_version_id, return_uri)
values (:'live', :'live_v1', 'https://live.example/z-return'), (:'live', :'live_v1', 'https://live.example/a-return');
select atum.register_app_version_network_origin(:'live', :'live_v1', 'https://data.live.example', array['connect']);
select atum.register_app_panel(:'live', :'live_v1',
  '{"profile":"atum.app-panel/1","default_page":"library","pages":[{"route_id":"library","glyph":"article"}]}'::jsonb);
insert into atum.app_version_action_capabilities(app_version_id, app_id, action_kind, action_domain,
  executor_kind, policy_expires_at)
values (:'live_v1', :'live', 'notes.create', 'self', 'provider', '2031-01-02T03:04:05.123456Z');
select atum.register_app_launch_endpoint(:'live', :'live_v1', '/atum/launch', array['library'],
  atum.app_launch_declaration_digest(:'live', :'live_v1', '/atum/launch', array['library'])) as live_endpoint \gset
update atum.apps set active_version_id = :'live_v1', status = 'active' where id = :'live';

select throws_ok(
  format($f$select atum.app_registry_draft_put('pgtap operator', %L, %L::jsonb)$f$, :'live',
    jsonb_build_object('id', gen_random_uuid(), 'version', '2.0.0-draft',
      'runtime_base_url', 'https://live.example', 'manifest_digest', :'live_digest', 'config_digest', repeat('c', 64))),
  'PT409', 'refused:draft_app_not_disabled_unpinned', 'draft_put refuses an active, pinned app');
update atum.apps set status = 'disabled', disabled_reason = 'pgtap' where id = :'live';
select throws_ok(
  format($f$select atum.app_registry_draft_put('pgtap operator', %L, %L::jsonb)$f$, :'live',
    jsonb_build_object('id', gen_random_uuid(), 'version', '2.0.0-draft',
      'runtime_base_url', 'https://live.example', 'manifest_digest', :'live_digest', 'config_digest', repeat('c', 64))),
  'PT409', 'refused:draft_app_not_disabled_unpinned', 'draft_put refuses a disabled app that is still pinned');
update atum.apps set status = 'active' where id = :'live';

-- 5. approval_bind ------------------------------------------------------------------------------
insert into atum.app_versions(id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
  manifest_digest, config_digest, status, conformance_status, conformance_evidence_digest)
values
  (:'acme_v1', :'acme', '1.0.0', 'remote', 'https://acme.example', 0, :'acme_digest', repeat('c', 64),
   'approved', 'passed', :'acme_evidence'),
  (:'acme_v2', :'acme', '1.1.0', 'remote', 'https://acme.example', 0, :'acme_digest', repeat('c', 64),
   'approved', 'passed', :'acme_evidence');

select set_config('test.acme', :'acme', true), set_config('test.acme_v1', :'acme_v1', true),
  set_config('test.acme_digest', :'acme_digest', true), set_config('test.acme_evidence', :'acme_evidence', true),
  set_config('test.ap1', :'ap1', true);
create function pg_temp.stmt(p_over jsonb default '{}'::jsonb) returns text language sql as $f$
  select (jsonb_build_object(
    'profile', 'atum.app-registration-approval/1', 'environment', 'atum-nonprod', 'project', 'b1-pgtap',
    'approval_id', current_setting('test.ap1'), 'generation', 1, 'supersedes', null,
    'key_id', 'reg-test-a', 'signer', 'signer@atum.test', 'origin', 'operator',
    'slug', 'acmeb1', 'app_id', current_setting('test.acme'), 'app_version_id', current_setting('test.acme_v1'),
    'manifest_digest', current_setting('test.acme_digest'), 'runtime_kind', 'remote',
    'runtime_base_url', 'https://acme.example', 'protocol_version', 0, 'config_digest', repeat('c', 64),
    'declarations_digest', repeat('d', 64), 'evidence_digest', current_setting('test.acme_evidence'),
    'review_digest', repeat('e', 64), 'issued_at', '2026-12-14T00:00:00Z') || p_over)::text
$f$;

-- Baselines, so the row-count assertions below hold whatever an earlier suite committed.
select (select count(*) from atum_private.app_registration_approvals) as approvals_base,
  (select count(*) from atum_private.app_registration_approval_withdrawals) as withdrawals_base,
  (select count(*) from atum_private.app_promotion_records) as records_base \gset

-- Each statement field refused in turn: shape for the fields the database cannot bind to a
-- row, equality with the locked rows for the rest.
select throws_ok(
  format($f$select atum.app_registry_approval_bind('pgtap operator', gen_random_uuid(), pg_temp.stmt(%L::jsonb), %L)$f$,
    c.over, :'sig'),
  c.code, c.message, 'bind refuses a mismatched ' || c.field)
from (values
  ('profile', '{"profile":"atum.app-registration-approval/2"}', '22023', 'refused:approval_statement_invalid:profile'),
  ('environment', '{"environment":"atum-dev"}', '22023', 'refused:approval_statement_invalid:environment'),
  ('project', '{"project":"X"}', '22023', 'refused:approval_statement_invalid:project'),
  ('approval_id', '{"approval_id":"not-a-uuid"}', '22023', 'refused:approval_statement_invalid:approval_id'),
  ('generation (not an integer from 1)', '{"generation":0}', '22023', 'refused:approval_statement_invalid:generation'),
  ('generation (non-consecutive)', '{"generation":2}', 'PT409', 'refused:approval_generation'),
  ('supersedes (not the version''s current generation)',
    '{"supersedes":"65100000-0000-4000-8000-0000000009ff"}', 'PT409', 'refused:approval_supersedes'),
  ('key_id', '{"key_id":"bad key"}', '22023', 'refused:approval_statement_invalid:key_id'),
  ('signer', '{"signer":"X"}', '22023', 'refused:approval_statement_invalid:signer'),
  ('origin', '{"origin":"self"}', '22023', 'refused:approval_statement_invalid:origin'),
  ('slug', '{"slug":"other-slug"}', '22023', 'refused:approval_mismatch:slug'),
  ('slug (digit initial)', '{"slug":"1app"}', '22023', 'refused:approval_statement_invalid:slug'),
  ('app_id', '{"app_id":"65100000-0000-4000-8000-0000000009fe"}', '22023', 'refused:approval_mismatch:app_id'),
  ('app_version_id', '{"app_version_id":"65100000-0000-4000-8000-0000000009fd"}', '22023',
    'refused:approval_mismatch:app_version_id'),
  ('app_version_id (another app''s version)', '{"app_version_id":"65100000-0000-4000-8000-0000000000b2"}', '22023',
    'refused:approval_mismatch:app_version_id'),
  ('manifest_digest', format('{"manifest_digest":"%s"}', repeat('9', 64)), '22023',
    'refused:approval_mismatch:manifest_digest'),
  ('runtime_kind', '{"runtime_kind":"internal","runtime_base_url":null}', '22023',
    'refused:approval_mismatch:runtime_kind'),
  ('runtime_base_url', '{"runtime_base_url":"https://evil.example"}', '22023',
    'refused:approval_mismatch:runtime_base_url'),
  ('runtime_base_url (null on a remote runtime)', '{"runtime_base_url":null}', '22023',
    'refused:approval_statement_invalid:runtime_base_url'),
  ('runtime_base_url (query)', '{"runtime_base_url":"https://acme.example/?x"}', '22023',
    'refused:approval_statement_invalid:runtime_base_url'),
  ('protocol_version', '{"protocol_version":1}', '22023', 'refused:approval_mismatch:protocol_version'),
  ('config_digest', format('{"config_digest":"%s"}', repeat('9', 64)), '22023',
    'refused:approval_mismatch:config_digest'),
  ('declarations_digest', '{"declarations_digest":"xyz"}', '22023',
    'refused:approval_statement_invalid:declarations_digest'),
  ('evidence_digest', format('{"evidence_digest":"%s"}', repeat('9', 64)), '22023',
    'refused:approval_mismatch:evidence_digest'),
  ('review_digest (null for an operator origin)', '{"review_digest":null}', '22023',
    'refused:approval_statement_invalid:review_digest'),
  ('issued_at', '{"issued_at":"2026-12-14 00:00:00"}', '22023', 'refused:approval_statement_invalid:issued_at'),
  ('issued_at (calendar)', '{"issued_at":"2026-02-29T00:00:00Z"}', '22023', 'refused:approval_statement_invalid:issued_at'),
  ('issued_at (hour)', '{"issued_at":"2026-12-14T24:00:00Z"}', '22023', 'refused:approval_statement_invalid:issued_at'),
  ('key set (an unknown key)', '{"extra":1}', '22023', 'refused:approval_statement_invalid:keys')
) c(field, over, code, message);
select throws_ok(
  format($f$select atum.app_registry_approval_bind('pgtap operator', %L, pg_temp.stmt(), 'short')$f$, :'op1'),
  '22023', 'refused:approval_signature_invalid', 'bind refuses a signature that is not 86 base64url characters');
select throws_ok(
  $f$select atum.app_registry_approval_bind(null, gen_random_uuid(), pg_temp.stmt(), repeat('A',85)||'B')$f$,
  '22023', 'refused:approval_signature_invalid', 'noncanonical base64url pad bits cannot enter the approval chain');
select is((select count(*)::integer from atum_private.app_registration_approvals) - :approvals_base, 0,
  'no refused bind left an approval row');

select pg_temp.stmt() as s1 \gset
select atum.app_registry_approval_bind('pgtap operator', :'op1', :'s1', :'sig') as bound1 \gset
select is(:'bound1'::jsonb ->> 'replayed', 'false', 'a matching statement binds generation 1');
select is((select jsonb_build_object('approval_id', approval_id, 'app_id', app_id, 'app_version_id', app_version_id,
             'generation', generation, 'supersedes', supersedes, 'manifest_digest', manifest_digest,
             'key_id', key_id, 'signer', signer)
           from atum_private.app_registration_approvals where operation_id = :'op1'),
  (select jsonb_build_object('approval_id', s -> 'approval_id', 'app_id', s -> 'app_id',
     'app_version_id', s -> 'app_version_id', 'generation', s -> 'generation', 'supersedes', s -> 'supersedes',
     'manifest_digest', s -> 'manifest_digest', 'key_id', s -> 'key_id', 'signer', s -> 'signer')
   from (select :'s1'::jsonb s) parsed),
  'bind writes every derived column from the parsed statement');
select is((select statement || '|' || statement_sha256 || '|' || signature || '|' || authenticated_actor
             || '|' || operator_label
           from atum_private.app_registration_approvals where operation_id = :'op1'),
  :'s1' || '|' || encode(sha256(convert_to(:'s1', 'UTF8')), 'hex') || '|' || :'sig' || '|' || session_user
    || '|pgtap operator',
  'bind stores the exact statement, its digest, the signature and the session login');
select is(atum.app_registry_approval_bind('a later label', :'op1', :'s1', :'sig') - 'replayed', :'bound1'::jsonb - 'replayed',
  'the same operation with the same statement returns the original row');
select is((select count(*)::integer from atum_private.app_registration_approvals) - :approvals_base, 1,
  'a replayed bind inserts nothing');
select throws_ok(
  format($f$select atum.app_registry_approval_bind('pgtap operator', %L, pg_temp.stmt(%L::jsonb), %L)$f$, :'op1',
    jsonb_build_object('approval_id', :'ap2', 'generation', 2, 'supersedes', :'ap1'), :'sig'),
  'PT409', 'refused:operation_conflict', 'the same operation with a different statement conflicts');
select throws_ok(
  format($f$select atum.app_registry_approval_bind('pgtap operator', %L, pg_temp.stmt(%L::jsonb), %L)$f$, :'op2',
    jsonb_build_object('approval_id', :'ap2', 'generation', 2), :'sig'),
  'PT409', 'refused:approval_supersedes', 'generation 2 must supersede the version''s current generation');
select throws_ok(
  format($f$select atum.app_registry_approval_bind('pgtap operator', %L, pg_temp.stmt(%L::jsonb), %L)$f$, :'op2',
    jsonb_build_object('generation', 2, 'supersedes', :'ap1'), :'sig'),
  'PT409', 'refused:approval_reused', 'an approval id cannot be bound twice');

select pg_temp.stmt(jsonb_build_object('approval_id', :'ap2', 'generation', 2, 'supersedes', :'ap1')) as s2 \gset
select is(atum.app_registry_approval_bind('pgtap operator', :'op2', :'s2', :'sig') ->> 'generation', '2',
  'generation 2 supersedes generation 1 of the same version');
select pg_temp.stmt(jsonb_build_object('approval_id', :'ap3', 'generation', 3, 'app_version_id', :'acme_v2')) as s3 \gset
select is(atum.app_registry_approval_bind('pgtap operator', :'op3', :'s3', :'sig') ->> 'supersedes', null,
  'a second version starts its own chain while the generation counts per app');
select throws_ok(
  format($f$select atum.app_registry_approval_bind('pgtap operator', gen_random_uuid(), pg_temp.stmt(%L::jsonb), %L)$f$,
    jsonb_build_object('approval_id', :'ap4', 'generation', 4, 'supersedes', :'ap1'), :'sig'),
  'PT409', 'refused:approval_supersedes', 'an older generation cannot be superseded again');

-- 6. approval_require_current --------------------------------------------------------------------
select encode(sha256(convert_to(:'s1', 'UTF8')), 'hex') as s1_sha,
  encode(sha256(convert_to(:'s2', 'UTF8')), 'hex') as s2_sha,
  encode(sha256(convert_to(:'s3', 'UTF8')), 'hex') as s3_sha \gset
select is(atum.app_registry_approval_require_current(gen_random_uuid(), :'acme_v1', :'s2_sha') ->> 'approval_id',
  :'ap2', 'require_current accepts the current generation');
select throws_ok(
  format($f$select atum.app_registry_approval_require_current(gen_random_uuid(), %L, %L)$f$, :'acme_v1', :'s1_sha'),
  'PT409', 'refused:approval_not_current', 'require_current refuses a superseded generation');
select throws_ok(
  format($f$select atum.app_registry_approval_require_current(gen_random_uuid(), %L, %L)$f$, :'live_v1', :'s1_sha'),
  'P0002', 'refused:approval_missing', 'require_current refuses a version with no approval');
select is((select count(*)::integer from atum_private.app_registration_approvals)
    + (select count(*)::integer from atum_private.app_registration_approval_withdrawals)
    + (select count(*)::integer from atum_private.app_promotion_records)
    - :approvals_base - :withdrawals_base - :records_base,
  3, 'require_current inserts nothing');

-- 7. Withdrawal: one row per approval -----------------------------------------------------------
select is(atum.app_registry_approval_withdraw('pgtap operator', :'op_withdraw_a', :'ap2', 'pgtap withdrawal') ->> 'already_withdrawn',
  'false', 'withdraw records the withdrawal');
select throws_ok(
  format($f$select atum.app_registry_approval_require_current(gen_random_uuid(), %L, %L)$f$, :'acme_v1', :'s2_sha'),
  'PT409', 'refused:approval_withdrawn', 'require_current refuses a withdrawn current generation');
select is(atum.app_registry_approval_withdraw('pgtap operator', :'op_withdraw_a', :'ap2', 'pgtap withdrawal') ->> 'already_withdrawn',
  'true', 'withdraw is idempotent per operation');
select throws_ok(
  format($f$select atum.app_registry_approval_withdraw(null,%L,%L,'different reason')$f$, :'op_withdraw_a', :'ap2'),
  'PT409', 'refused:operation_conflict', 'a withdrawal replay cannot silently change its reason');
select is(atum.app_registry_approval_withdraw('pgtap operator', :'op_withdraw_b', :'ap2', 'a second reason') ->> 'operation_id',
  :'op_withdraw_a', 'a second withdrawal of the same approval returns the first and changes nothing');
select is((select count(*)::integer from atum_private.app_registration_approval_withdrawals
           where approval_id = :'ap2'), 1, 'withdrawal is one row per approval');
-- Revision 3a: one revoke operation across two approved versions and an already-withdrawn approval.
select atum.app_registry_approval_withdraw('pgtap operator', :'op_revoke', :'ap1', 'pgtap revoke');
select atum.app_registry_approval_withdraw('pgtap operator', :'op_revoke', :'ap2', 'pgtap revoke');
select atum.app_registry_approval_withdraw('pgtap operator', :'op_revoke', :'ap3', 'pgtap revoke');
select is((select count(*)::integer from atum_private.app_registration_approval_withdrawals
           where operation_id = :'op_revoke'), 2,
  'one operation withdraws every remaining approval and skips the one already withdrawn');
select atum.app_registry_approval_withdraw('pgtap operator', :'op_revoke', :'ap1', 'pgtap revoke');
select atum.app_registry_approval_withdraw('pgtap operator', :'op_revoke', :'ap3', 'pgtap revoke');
select is((select count(*)::integer from atum_private.app_registration_approval_withdrawals) - :withdrawals_base, 3,
  'replaying the same revoke operation conflicts with nothing and adds nothing');
select throws_ok(
  $f$select atum.app_registry_approval_withdraw('pgtap operator', gen_random_uuid(), gen_random_uuid(), 'pgtap withdrawal')$f$,
  'P0002', 'refused:approval_missing', 'an unknown approval cannot be withdrawn');

-- 8. Promotion records: receipts and the unsigned rehearsal -------------------------------------
select jsonb_build_object('plan_sha256', repeat('e', 64), 'from_state', 'absent', 'to_state', 'live') as receipt \gset
select throws_ok(
  format($f$select atum.app_promotion_record_append(null,%L,'receipt',%L,repeat('e',64),%L)$f$,
         :'acme', :'op_receipt', :'receipt'),
  'PT409', 'refused:receipt_approval_mismatch', 'an unbound operation cannot record a first activation');
select throws_ok(
  format($f$select atum.app_promotion_record_append(null,%L,'receipt',%L,repeat('e',64),%L)$f$,
         :'acme', :'op3', :'receipt'),
  'PT409', 'refused:receipt_approval_mismatch', 'a bind without a pin cannot report success');
select throws_ok(
  format($f$select atum.app_promotion_record_append(null,%L,'receipt',%L,repeat('e',64),%L)$f$,
         :'acme', :'op_receipt', :'receipt'::jsonb - 'to_state'),
  '22023', 'app_registry_invalid:receipt_transition', 'a partial transition cannot be a receipt');
select throws_ok(
  format($f$select atum.app_promotion_record_append(null,%L,'receipt',%L,repeat('a',64),%L)$f$,
         :'acme', :'op3', replace(:'receipt',repeat('e',64),repeat('a',64))),
  'PT409', 'refused:operation_conflict', 'an operator receipt must match its signed review digest');
select atum.app_promotion_record_append(null, :'acme', 'plan', :'op_receipt', repeat('a',64),
  jsonb_build_object('plan_sha256',repeat('a',64)));
select throws_ok(
  format($f$select atum.app_promotion_record_append(null,%L,'plan',%L,repeat('a',64),
    jsonb_build_object('plan_sha256',repeat('a',64),'changed',true))$f$, :'acme', :'op_receipt'),
  'PT409', 'refused:operation_conflict', 'a plan cannot be rewritten under the same key');
select throws_ok(
  format($f$select atum.app_promotion_record_append(null,%L,'rehearsal',%L,repeat('b',64),
    jsonb_build_object('plan_sha256',repeat('b',64)))$f$, :'acme', :'op_receipt'),
  'PT409', 'refused:operation_conflict', 'a rehearsal cannot change its operation plan');
select is(atum.app_promotion_record_by_operation(gen_random_uuid()), null::jsonb,
  'an unknown operation id has no receipt');
select throws_ok(
  format($f$select atum.app_promotion_record_append('pgtap operator', %L, 'plan', null, %L,
            jsonb_build_object('plan_sha256', %L))$f$, :'acme', repeat('a', 64), repeat('b', 64)),
  '22023', 'refused:promotion_record_plan_mismatch', 'a body naming another plan is refused');
select throws_ok(
  format($f$select atum.app_promotion_record_append('pgtap operator', %L, 'plan', null, %L,
            jsonb_build_object('plan_sha256', %L, 'steps', jsonb_build_array(jsonb_build_object('webhook_secret', 'x'))))$f$,
    :'acme', repeat('a', 64), repeat('a', 64)),
  '22023', 'refused:promotion_record_secret_key', 'a body with a key named like a secret is refused at any depth');
select throws_ok(
  format($f$select atum.app_promotion_record_append('pgtap operator', %L, 'receipt', null, %L,
            jsonb_build_object('plan_sha256', %L))$f$, :'acme', repeat('a', 64), repeat('a', 64)),
  '22023', 'app_registry_invalid:promotion_record', 'a receipt needs an operation id');
select is((select jsonb_array_length(atum.app_promotion_record_read(:'acme'))), 1,
  'record_read lists the app''s records');

select is((select tgdeferrable::text || ',' || tginitdeferred::text from pg_trigger
           where tgname = 'app_promotion_records_unsigned_cannot_commit'),
  'true,true', 'the unsigned-rehearsal guard is a deferred constraint trigger');
-- COMMIT is where deferred constraints fire. `set constraints ... immediate` fires the same
-- queue inside this suite's transaction; the native harness proves the real COMMIT.
select throws_ok(
  format($f$do $do$ begin
    perform atum.app_promotion_record_append('pgtap operator', %L, 'unsigned_rehearsal', null, %L,
      jsonb_build_object('plan_sha256', %L, 'result', 'would_apply'));
    if not exists (select 1 from atum_private.app_promotion_records where kind = 'unsigned_rehearsal') then
      raise exception 'unsigned_rehearsal_row_missing_before_commit';
    end if;
    set constraints atum_private.app_promotion_records_unsigned_cannot_commit immediate;
  end $do$$f$, :'acme', repeat('a', 64), repeat('a', 64)),
  '23514', 'unsigned_plan_cannot_commit', 'a transaction holding an unsigned_rehearsal record cannot commit');
select lives_ok(
  format($f$do $do$ begin
    perform atum.app_promotion_record_append('pgtap operator', %L, 'rehearsal', null, %L,
      jsonb_build_object('plan_sha256', %L, 'result', 'would_apply'));
    set constraints atum_private.app_promotion_records_unsigned_cannot_commit immediate;
  end $do$$f$, :'acme', repeat('a', 64), repeat('a', 64)),
  'a signed rehearsal record passes the same check');

-- 9. Icons --------------------------------------------------------------------------------------
select encode(sha256('b1 icon ok'), 'hex') as icon_ok, encode(sha256('b1 icon webp'), 'hex') as icon_webp,
  encode(sha256('b1 icon wide'), 'hex') as icon_wide, encode(sha256('b1 icon big'), 'hex') as icon_big,
  encode(sha256('b1 icon pending'), 'hex') as icon_pending, encode(sha256('b1 icon unknown'), 'hex') as icon_unknown \gset
select throws_ok(
  format($f$select atum.app_icon_approve('pgtap operator', gen_random_uuid(), %L, %L::jsonb)$f$, :'acme',
    jsonb_build_object('sha256', :'icon_webp', 'mime', 'image/webp', 'bytes', 9000, 'width', 512, 'height', 512)),
  '22023', 'refused:icon_not_png', 'icon approval refuses a non-PNG');
select throws_ok(
  format($f$select atum.app_icon_approve('pgtap operator', gen_random_uuid(), %L, %L::jsonb)$f$, :'acme',
    jsonb_build_object('sha256', :'icon_wide', 'mime', 'image/png', 'bytes', 9000, 'width', 512, 'height', 384)),
  '22023', 'refused:icon_not_square', 'icon approval refuses a non-square image');
select throws_ok(
  format($f$select atum.app_icon_approve('pgtap operator', gen_random_uuid(), %L, %L::jsonb)$f$, :'acme',
    jsonb_build_object('sha256', :'icon_big', 'mime', 'image/png', 'bytes', 131073, 'width', 512, 'height', 512)),
  '22023', 'refused:icon_too_large', 'icon approval refuses an image over 131,072 bytes');
select is((select count(*)::integer from atum.look_assets
           where sha256 in (:'icon_webp', :'icon_wide', :'icon_big')), 0,
  'a refused icon leaves no asset row');
select is(atum.app_icon_approve('pgtap operator', :'op_icon', :'acme',
    jsonb_build_object('sha256', :'icon_ok', 'mime', 'image/png', 'bytes', 131072, 'width', 512, 'height', 512)) ->> 'approved',
  'true', 'icon approval accepts a square PNG at the byte budget');
select is((select count(*)::integer from atum.look_assets a
           where a.sha256 = :'icon_ok' and (a.stored_at is null or a.approved_at is null or a.approved_by is null)),
  0, 'the approved icon is not left stored-but-unapproved');
select is((select approved_by || ',' || (approved_at is not null)::text from atum.look_asset_approvals
           where canonical_sha256 = :'icon_ok' and publisher_kind = 'app' and app_id = :'acme'),
  session_user || ',true', 'the publisher approval is recorded for this app with the session login');
select is(atum.app_icon_approve('pgtap operator', :'op_icon', :'acme',
    jsonb_build_object('sha256', :'icon_ok', 'mime', 'image/png', 'bytes', 131072, 'width', 512, 'height', 512)) ->> 'replayed',
  'true', 'icon approval is idempotent per operation');
select throws_ok(
  format($f$select atum.app_icon_approve('pgtap operator', %L, %L, %L::jsonb)$f$, :'op_icon', :'live',
    jsonb_build_object('sha256', :'icon_ok', 'mime', 'image/png', 'bytes', 131072, 'width', 512, 'height', 512)),
  'PT409', 'refused:operation_conflict', 'the same operation cannot approve an icon for another app');
select throws_ok(
  format($f$select atum.app_icon_approve('pgtap operator', gen_random_uuid(), %L, %L::jsonb)$f$, :'live',
    jsonb_build_object('sha256', :'icon_ok', 'mime', 'image/png', 'bytes', 4096, 'width', 512, 'height', 512)),
  'PT409', 'look_asset_digest_conflict', 'a digest cannot be re-approved with different metadata');

-- look_assets_exist: the exact shape B3's readPublishedAppIcons decodes.
select atum.look_asset_register('pgtap operator', jsonb_build_object('sha256', :'icon_pending',
  'canonical_sha256', :'icon_pending', 'kind', 'raster', 'mime', 'image/png', 'bytes', 5000, 'width', 256,
  'height', 256, 'use', 'full', 'publisher', jsonb_build_object('kind', 'app', 'app_id', :'acme')));
select is(atum.look_assets_exist(array[:'icon_unknown', :'icon_ok', :'icon_pending']),
  (select jsonb_agg(e order by e ->> 'sha256') from (values
    (jsonb_build_object('sha256', :'icon_ok', 'mime', 'image/png', 'bytes', 131072,
      'approvals', jsonb_build_array(jsonb_build_object('publisher_kind', 'app', 'app_id', :'acme')))),
    (jsonb_build_object('sha256', :'icon_pending', 'mime', 'image/png', 'bytes', 5000,
      'approvals', '[]'::jsonb))) v(e)),
  'look_assets_exist returns { sha256, mime, bytes, approvals } per stored digest, approved rows only, and omits unknown digests');
select is(atum.look_assets_exist(array[:'icon_unknown']), '[]'::jsonb,
  'look_assets_exist returns no entry for a digest the store does not hold');
select is(atum.look_assets_exist(array[]::text[]), '[]'::jsonb, 'look_assets_exist accepts an empty batch');
set local role service_role;
select is(atum.look_assets_exist(p_sha256 => array[:'icon_ok', null, :'icon_ok']),
  atum.look_assets_exist(array[:'icon_ok']), 'B3 named RPC deduplicates and omits null elements');
select throws_ok('select atum.look_assets_exist(p_sha256 => null)',
  '22023','app_registry_invalid:look_asset_digests', 'a null batch is invalid');
reset role;
select throws_ok(
  $f$select atum.look_assets_exist((select array_agg(md5(n::text) || md5(n::text)) from generate_series(1, 129) n))$f$,
  '22023', 'app_registry_invalid:look_asset_digests', 'look_assets_exist refuses more than 128 digests');
select lives_ok(
  $f$select atum.look_assets_exist((select array_agg(md5(n::text) || md5(n::text)) from generate_series(1, 128) n))$f$,
  'look_assets_exist accepts a batch of 128');

-- 10. look_pack_restore --------------------------------------------------------------------------
insert into atum.look_packs(id, publisher_kind, app_id, pack_key, name)
values (:'pack_acme', 'app', :'acme', 'acmeb1', '{"vi":"Acme","en":"Acme"}'),
       (:'pack_live', 'app', :'live', 'liveb1', '{"vi":"Live","en":"Live"}');
insert into atum.look_pack_versions(pack_id, version, state, submission, published, digest, source, submitted_by,
  published_at, withdrawn_at)
select p.pack, p.version, p.state, '{}'::jsonb, jsonb_build_object('digest', d.digest), d.digest, 'submission',
  'pgtap operator', clock_timestamp(), case when p.state = 'withdrawn' then clock_timestamp() end
from (values (:'pack_acme'::uuid, 1, 'published'), (:'pack_acme'::uuid, 2, 'published'),
             (:'pack_acme'::uuid, 3, 'withdrawn'), (:'pack_live'::uuid, 1, 'published')) p(pack, version, state)
cross join lateral (select encode(sha256(convert_to(p.pack::text || p.version::text, 'UTF8')), 'hex') digest) d;
update atum.look_packs set current_version = 2 where id = :'pack_acme';
update atum.look_packs set current_version = 1 where id = :'pack_live';

select throws_ok(
  format($f$select atum.look_pack_restore('pgtap operator', gen_random_uuid(), %L, 2, 3)$f$, :'pack_acme'),
  'PT409', 'refused:look_version_not_published', 'restore refuses a version that is not published');
select throws_ok(
  format($f$select atum.look_pack_restore('pgtap operator', gen_random_uuid(), %L, 1, 1)$f$, :'pack_acme'),
  'PT409', 'refused:look_pointer_moved', 'restore refuses when the pointer is not the expected one');
select is(atum.look_pack_restore('pgtap operator', :'op_look', :'pack_acme', 2, 1) ->> 'current_version', '1',
  'restore sets the pointer back to a published prior version');
select is((select current_version from atum.look_packs where id = :'pack_acme'), 1,
  'the pack pointer is the restored version');
select is(atum.look_pack_restore('pgtap operator', :'op_look', :'pack_acme', 2, 1) ->> 'replayed', 'true',
  'restore is idempotent per operation');
select throws_ok(
  format($f$select atum.look_pack_restore('pgtap operator', gen_random_uuid(), %L, 2, 1)$f$, :'pack_acme'),
  'PT409', 'refused:look_pointer_moved', 'a fresh operation refuses once the pointer has moved');
select throws_ok(
  format($f$select atum.look_pack_restore('pgtap operator', %L, %L, 1, null)$f$, :'op_look_null', :'pack_live'),
  'PT409', 'refused:look_prior_pointer_not_null', 'a null restore needs a captured prior pointer that was null');
select atum.app_promotion_record_append('pgtap operator', :'live', 'look_pointer', null, null,
  '{"pack_id":null,"current_version":null,"version_digest":null,"icon_sha256":null}'::jsonb);
select is(atum.look_pack_restore('pgtap operator', :'op_look_null', :'pack_live', 1, null) -> 'current_version',
  'null'::jsonb, 'a null restore clears the pointer when the captured prior pointer was null');
select is((select current_version from atum.look_packs where id = :'pack_live'), null::integer,
  'the pack pointer is null again after the null restore');
select is((select v.state from atum.look_pack_versions v where v.pack_id = :'pack_live' and v.version = 1),
  'withdrawn', 'the null restore withdrew the version this promotion published');
select throws_ok(
  format($f$select atum.app_promotion_record_append('pgtap operator', %L, 'look_pointer', null, null,
            '{"pack_id":null,"current_version":2,"version_digest":null,"icon_sha256":null}'::jsonb)$f$, :'live'),
  '22023', 'app_registry_invalid:look_pointer', 'a look_pointer body must keep its strict shape');

-- 11. app_registry_resolve: one snapshot ---------------------------------------------------------
select atum.set_app_launch_endpoint_enabled(:'live_endpoint', true);
select set_config('test.ap_live', :'ap_live', true), set_config('test.live', :'live', true),
  set_config('test.live_v1', :'live_v1', true), set_config('test.live_digest', :'live_digest', true);
select pg_temp.stmt(jsonb_build_object('approval_id', :'ap_live', 'slug', 'liveb1', 'app_id', :'live',
  'app_version_id', :'live_v1', 'manifest_digest', :'live_digest', 'runtime_base_url', 'https://live.example',
  'evidence_digest', repeat('e', 64))) as s_live \gset
select atum.app_registry_approval_bind('pgtap operator', :'op_live', :'s_live', :'sig');
select atum.app_promotion_record_append(null, :'live', 'receipt', :'op_live', repeat('e',64),
  :'receipt'::jsonb) ->> 'id' as receipt_id \gset
select is(atum.app_promotion_record_by_operation(:'op_live') ->> 'id', :'receipt_id',
  'a receipt is found by its operation id');
select throws_ok(
  format($f$select atum.app_promotion_record_append(null,%L,'receipt',%L,repeat('e',64),%L)$f$,
         :'live', :'op_live', :'receipt'),
  'PT409', 'refused:operation_conflict', 'a second receipt for the same operation id is refused');
select throws_ok(
  format($f$select atum.app_promotion_record_append(null,%L,'stop',%L,null,'{}')$f$, :'live', :'op_live'),
  'PT409', 'refused:operation_conflict', 'a stop cannot reuse a receipt''s operation id');
select throws_ok(
  format($f$select atum.app_registry_approval_withdraw(null,%L,%L,'pgtap revoke')$f$, :'op_revoke', :'ap_live'),
  'PT409', 'refused:operation_conflict', 'a multi-version revoke cannot cross app identities');
select atum.app_registry_resolve('liveb1') as resolved \gset

select is(atum.app_registry_resolve('b1-unknown-slug'), null::jsonb, 'resolve returns null for an unknown slug');
select is((select array_agg(k order by k) from jsonb_object_keys(:'resolved'::jsonb) k),
  array['app','approval','approval_generations','declarations','document','served','version'],
  'resolve returns the seven parts of the projection');
select is((:'resolved'::jsonb -> 'version') - array['created_at','updated_at','approved_at','conformance_checked_at',
    'first_activated_at','retired_at'],
  jsonb_build_object('id', :'live_v1', 'app_id', :'live', 'version', '1.0.0', 'runtime_kind', 'remote',
    'runtime_base_url', 'https://live.example', 'protocol_version', 0, 'manifest_digest', :'live_digest',
    'config_digest', repeat('c', 64), 'status', 'approved', 'conformance_status', 'passed',
    'conformance_evidence_digest', repeat('e', 64)),
  'resolve returns the pinned version''s runtime and digest fields');
select is(:'resolved'::jsonb ->> 'document', :'live_doc', 'resolve returns the document for the pinned digest');
select is(:'resolved'::jsonb -> 'declarations',
  jsonb_build_object('app_version_id', :'live_v1',
    'return_uris', jsonb_build_array('https://live.example/a-return', 'https://live.example/z-return'),
    'lifecycle', null,
    'launch', jsonb_build_object('profile', 'atum.app-launch/1', 'path', '/atum/launch',
      'session_route_ids', jsonb_build_array('library'), 'audience', null, 'embed', false),
    'network_origins', jsonb_build_array(jsonb_build_object('origin', 'https://data.live.example',
      'kinds', jsonb_build_array('connect'))),
    'action_capabilities', jsonb_build_array(jsonb_build_object('action_kind', 'notes.create',
      'action_domain', 'self', 'executor_kind', 'provider', 'policy_expires_at', '2031-01-02T03:04:05.123456Z')),
    'panel', '{"profile":"atum.app-panel/1","default_page":"library","pages":[{"route_id":"library","glyph":"article"}]}'::jsonb),
  'resolve returns the six declarations as immutable binding fields');
select isnt(:'resolved'::jsonb #> '{served,launch}', 'null'::jsonb, 'the enabled launch declaration is served');
select is(:'resolved'::jsonb #> '{served,launch}', atum.app_launch_declaration(:'live'),
  'served.launch is exactly what atum.app_launch_declaration returns');
select is(:'resolved'::jsonb #> '{served,network}', atum.app_network_declaration(:'live'),
  'served.network is exactly what atum.app_network_declaration returns');
select is(:'resolved'::jsonb #> '{served,panel}', atum.app_panel_declaration(:'live'),
  'served.panel is exactly what atum.app_panel_declaration returns');
select is(jsonb_build_array(:'resolved'::jsonb #> '{served,launch,app_version_id}',
    :'resolved'::jsonb #> '{served,network,app_version_id}', :'resolved'::jsonb #> '{served,panel,app_version_id}',
    :'resolved'::jsonb #> '{declarations,app_version_id}'),
  jsonb_build_array(:'live_v1', :'live_v1', :'live_v1', :'live_v1'),
  'every served projection names the version its declarations belong to');
select is(jsonb_build_array(:'resolved'::jsonb #> '{served,launch,path}',
    :'resolved'::jsonb #> '{served,launch,session_route_ids}', :'resolved'::jsonb #> '{served,panel,panel}',
    (select jsonb_agg(o -> 'origin') from jsonb_array_elements(:'resolved'::jsonb #> '{served,network,network_origins}') o)),
  jsonb_build_array(:'resolved'::jsonb #> '{declarations,launch,path}',
    :'resolved'::jsonb #> '{declarations,launch,session_route_ids}', :'resolved'::jsonb #> '{declarations,panel}',
    (select jsonb_agg(o -> 'origin') from jsonb_array_elements(:'resolved'::jsonb #> '{declarations,network_origins}') o)),
  'the served binding fields equal the declarations in the same result');
-- One statement, one snapshot: the read is STABLE sql that reaches only STABLE functions and
-- never the VOLATILE declaration functions, each of which would take a snapshot of its own.
select is((select string_agg(p.proname || ':' || l.lanname || ':' || p.provolatile::text, ',' order by p.proname)
           from pg_proc p join pg_language l on l.oid = p.prolang
           where p.oid in ('atum.app_registry_resolve(text)'::regprocedure, 'atum.app_registry_active()'::regprocedure,
             'atum_private.app_registry_projection(atum.apps)'::regprocedure,
             'atum_private.app_registry_declarations(uuid,uuid)'::regprocedure,
             'atum_private.app_registry_current_approval(uuid,uuid)'::regprocedure)),
  'app_registry_active:sql:s,app_registry_current_approval:sql:s,app_registry_declarations:sql:s,app_registry_projection:sql:s,app_registry_resolve:sql:s',
  'resolve and every function it reaches are single-statement STABLE sql');
select is((select count(*)::integer from pg_proc p
           where p.oid in ('atum.app_registry_resolve(text)'::regprocedure, 'atum.app_registry_active()'::regprocedure,
             'atum_private.app_registry_projection(atum.apps)'::regprocedure,
             'atum_private.app_registry_declarations(uuid,uuid)'::regprocedure,
             'atum_private.app_registry_current_approval(uuid,uuid)'::regprocedure)
             and p.prosrc ~ 'app_(launch|network|panel)_declaration'),
  0, 'the resolve read never calls a declaration function that would open a second snapshot');
select is((:'resolved'::jsonb -> 'approval') - array['created_at','withdrawal'],
  (select to_jsonb(a) - 'created_at' from atum_private.app_registration_approvals a where a.approval_id = :'ap_live'),
  'resolve returns the current approval generation as its complete row');
select is(:'resolved'::jsonb #> '{approval,withdrawal}', 'null'::jsonb, 'an unwithdrawn approval has a null withdrawal');
select is(:'resolved'::jsonb -> 'approval_generations', '1'::jsonb, 'resolve counts the pinned version''s generations');
select atum.app_registry_approval_withdraw('pgtap operator', gen_random_uuid(), :'ap_live', 'pgtap withdrawal');
select is(atum.app_registry_resolve('liveb1') #>> '{approval,withdrawal,reason}', 'pgtap withdrawal',
  'resolve returns the current approval with its withdrawal');
update atum.apps set status = 'disabled', disabled_reason = 'pgtap' where id = :'live';
select is(atum.app_registry_resolve('liveb1') -> 'served',
  jsonb_build_object('launch', atum.app_launch_declaration(:'live'), 'network', atum.app_network_declaration(:'live'),
    'panel', atum.app_panel_declaration(:'live')),
  'served follows the declaration functions when the app stops serving');
select is(atum.app_registry_resolve('liveb1') -> 'served', '{"launch":null,"network":null,"panel":null}'::jsonb,
  'a disabled app serves no projection while its declarations stay readable');
update atum.apps set status = 'active' where id = :'live';
select is(atum.app_registry_resolve('acmeb1') - 'app',
  '{"version":null,"document":null,"declarations":null,"approval":null,"approval_generations":0,"served":{"launch":null,"network":null,"panel":null}}'::jsonb,
  'an unpinned app resolves with no version, document, declarations or approval');

-- 12. Private sources and placeholders ------------------------------------------------------------
select '[{"id":"b1.notes","kind":"notes","authority":"matrix_owner_room","optOutGate":"team_spaces","revision":1,"readCapabilities":[{"operationRef":"notes/list","backgroundSafe":true}],"scan":{"operationRef":"notes/list","cursorSemantics":"opaque-v1"},"provenanceTags":["app"],"policyTags":["private"]}]' as sources \gset
select is(atum.app_agent_sources_put('pgtap operator', :'acme', :'acme_v1', :'sources'::jsonb) ->> 'authenticated_actor',
  session_user::text, 'agent sources are stored with the session login');
select is((select e -> 'sources' from jsonb_array_elements(atum.app_agent_sources_read()) e
           where e ->> 'app_id' = :'acme'), :'sources'::jsonb, 'agent sources read back for the exact app');
select throws_ok(
  format($f$select atum.app_agent_sources_put('pgtap operator', %L, %L, %L::jsonb)$f$, :'acme', :'acme_v1',
    jsonb_set(:'sources'::jsonb, '{0,authority}', '"anyone"')),
  '22023', 'app_registry_invalid:agent_sources', 'an agent source outside the template schema is refused');
select throws_ok(
  format($f$select atum.app_agent_sources_put('pgtap operator', %L, %L, %L::jsonb)$f$, :'acme', :'live_v1', :'sources'),
  'P0002', 'refused:version_missing', 'agent sources must name a version of the same app');
select is(atum.app_catalog_placeholders_put('pgtap operator', jsonb_build_object(
    'app_id', '65100000-0000-4000-8000-000000000401', 'slug', 'b1-placeholder',
    'placeholder_version_id', '65100000-0000-4000-8000-000000000402',
    'name', '{"vi":"Sắp có","en":"Coming soon"}'::jsonb, 'avatar_src', '/specialists/b1.png')) ->> 'slug',
  'b1-placeholder', 'a placeholder row is stored');
select is((select e -> 'name' from jsonb_array_elements(atum.app_catalog_placeholders_read()) e
           where e ->> 'slug' = 'b1-placeholder'), '{"vi":"Sắp có","en":"Coming soon"}'::jsonb,
  'placeholders read back');
select throws_ok(
  format($f$select atum.app_catalog_placeholders_put('pgtap operator', %L::jsonb)$f$, jsonb_build_object(
    'app_id', '65100000-0000-4000-8000-000000000403', 'slug', 'b1-issuable',
    'placeholder_version_id', :'live_v1', 'name', '{"vi":"X","en":"X"}'::jsonb, 'avatar_src', null)),
  'PT409', 'refused:placeholder_identity_issuable', 'a placeholder cannot take a real version id');
select throws_ok(
  format($f$select atum.app_catalog_placeholders_put('pgtap operator', %L::jsonb)$f$, jsonb_build_object(
    'app_id', :'live', 'slug', 'liveb1', 'placeholder_version_id', '65100000-0000-4000-8000-000000000404',
    'name', '{"vi":"X","en":"X"}'::jsonb, 'avatar_src', null)),
  'PT409', 'refused:placeholder_identity_issuable', 'a placeholder cannot shadow an active, pinned app');
select throws_ok(
  format($f$select atum.app_catalog_placeholders_put('pgtap operator', %L::jsonb)$f$, jsonb_build_object(
    'app_id', '65100000-0000-4000-8000-000000000405', 'slug', 'b1-bad',
    'placeholder_version_id', '65100000-0000-4000-8000-000000000406',
    'name', '{"vi":"X"}'::jsonb, 'avatar_src', null)),
  '22023', 'app_registry_invalid:placeholder', 'a placeholder needs both localized names');

-- 13. The five insert-only tables of plan 2.4, and the registry actions table --------------------
select throws_ok(format('update atum_private.%I set authenticated_actor = authenticated_actor', t.name),
  '22023', 'app_registry_row_immutable', t.name || ' refuses UPDATE')
from registry_tables t where t.insert_only order by t.name;
select throws_ok(format('delete from atum_private.%I', t.name),
  '22023', 'app_registry_row_immutable', t.name || ' refuses DELETE')
from registry_tables t where t.insert_only order by t.name;
select is((select count(*)::integer from registry_tables t where t.insert_only
           and exists (select 1 from pg_trigger g where g.tgrelid = ('atum_private.' || t.name)::regclass
                       and g.tgname = t.name || '_no_truncate')),
  6, 'each insert-only table also refuses TRUNCATE');
select throws_ok(format('truncate atum_private.%I cascade', t.name),
  '22023', 'app_registry_row_immutable', t.name || ' refuses TRUNCATE')
from registry_tables t where t.insert_only order by t.name;
select is((select bool_and(n > 0) from (
    select count(*) n from atum_private.app_registration_documents union all
    select count(*) from atum_private.app_registration_approvals union all
    select count(*) from atum_private.app_registration_approval_withdrawals union all
    select count(*) from atum_private.app_attestation_evidence union all
    select count(*) from atum_private.app_promotion_records union all
    select count(*) from atum_private.app_registry_actions) c),
  true, 'the UPDATE and DELETE refusals above ran against real rows in every insert-only table');

-- 14. Two-login attribution (plan 2.15) -----------------------------------------------------------
create role b1_registry_operator_one login;
create role b1_registry_operator_two login;
grant atum_app_registry_authority to b1_registry_operator_one, b1_registry_operator_two;
-- approval_bind is executor-only. Two executor logins are modelled by an EXECUTE grant that
-- lives and dies with this transaction; every other call below goes through the authority role.
grant usage on schema atum to b1_registry_operator_one, b1_registry_operator_two;
grant execute on function atum.app_registry_approval_bind(text, uuid, text, text)
  to b1_registry_operator_one, b1_registry_operator_two;

insert into atum.apps(id, slug, display_name, verification_tier)
values ('65100000-0000-4000-8000-000000000501', 'attrone', 'Attr One', 'unverified'),
       ('65100000-0000-4000-8000-000000000502', 'attrtwo', 'Attr Two', 'unverified');
select jsonb_build_object('appId', '65100000-0000-4000-8000-000000000501',
    'specialist', jsonb_build_object('id', 'attrone'))::text as doc_one,
  jsonb_build_object('appId', '65100000-0000-4000-8000-000000000502',
    'specialist', jsonb_build_object('id', 'attrtwo'))::text as doc_two \gset
select encode(sha256(convert_to(:'doc_one', 'UTF8')), 'hex') as digest_one,
  encode(sha256(convert_to(:'doc_two', 'UTF8')), 'hex') as digest_two,
  encode(sha256('b1 icon one'), 'hex') as icon_one, encode(sha256('b1 icon two'), 'hex') as icon_two \gset
insert into atum.app_versions(id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
  manifest_digest, config_digest, status, conformance_status, conformance_evidence_digest)
values
  ('65100000-0000-4000-8000-000000000511', '65100000-0000-4000-8000-000000000501', '1.0.0', 'remote',
   'https://acme.example', 0, :'digest_one', repeat('c', 64), 'approved', 'passed', :'acme_evidence'),
  ('65100000-0000-4000-8000-000000000512', '65100000-0000-4000-8000-000000000502', '1.0.0', 'remote',
   'https://acme.example', 0, :'digest_two', repeat('c', 64), 'approved', 'passed', :'acme_evidence');
select pg_temp.stmt(jsonb_build_object('approval_id', :'ap_one', 'slug', 'attrone',
    'app_id', '65100000-0000-4000-8000-000000000501', 'app_version_id', '65100000-0000-4000-8000-000000000511',
    'manifest_digest', :'digest_one')) as s_one,
  pg_temp.stmt(jsonb_build_object('approval_id', :'ap_two', 'slug', 'attrtwo',
    'app_id', '65100000-0000-4000-8000-000000000502', 'app_version_id', '65100000-0000-4000-8000-000000000512',
    'manifest_digest', :'digest_two')) as s_two \gset

set local session authorization b1_registry_operator_one;
set local role atum_app_registry_authority;
select atum.app_registry_document_put('one shared label', '65100000-0000-4000-8000-000000000501', :'doc_one') ->> 'manifest_digest';
select atum.app_icon_approve('one shared label', '65100000-0000-4000-8000-000000000521',
  '65100000-0000-4000-8000-000000000501',
  jsonb_build_object('sha256', :'icon_one', 'mime', 'image/png', 'bytes', 2048, 'width', 256, 'height', 256)) ->> 'approved';
-- With the authority role assumed, the operator reaches the registry only through its functions.
do $do$
begin
  begin
    perform 1 from atum_private.app_registration_documents;
  exception when insufficient_privilege then
    begin
      insert into atum.apps(id, slug, display_name, verification_tier)
      values (gen_random_uuid(), 'directwrite', 'Direct', 'unverified');
    exception when insufficient_privilege then
      begin
        perform atum.app_registry_approval_bind('one shared label', gen_random_uuid(), '{}', 'x');
      exception when insufficient_privilege then
        return;
      end;
    end;
  end;
  raise exception 'authority_role_reached_a_table_or_the_executor_function_directly';
end $do$;
reset role;
select atum.app_registry_approval_bind('one shared label', '65100000-0000-4000-8000-000000000531', :'s_one', :'sig') ->> 'generation';
set local role atum_app_registry_authority;
select atum.app_registry_approval_withdraw('one shared label', '65100000-0000-4000-8000-000000000541', :'ap_one',
  'attribution withdrawal') ->> 'approval_id';
reset role;
reset session authorization;

set local session authorization b1_registry_operator_two;
set local role atum_app_registry_authority;
select atum.app_registry_document_put('one shared label', '65100000-0000-4000-8000-000000000502', :'doc_two') ->> 'manifest_digest';
select atum.app_icon_approve('one shared label', '65100000-0000-4000-8000-000000000522',
  '65100000-0000-4000-8000-000000000502',
  jsonb_build_object('sha256', :'icon_two', 'mime', 'image/png', 'bytes', 2048, 'width', 256, 'height', 256)) ->> 'approved';
reset role;
select atum.app_registry_approval_bind('one shared label', '65100000-0000-4000-8000-000000000532', :'s_two', :'sig') ->> 'generation';
set local role atum_app_registry_authority;
select atum.app_registry_approval_withdraw('one shared label', '65100000-0000-4000-8000-000000000542', :'ap_two',
  'attribution withdrawal') ->> 'approval_id';
reset role;
reset session authorization;

select pass('an operator login that assumed the authority role called its functions and was denied the tables and the executor function');
select is((select array_agg(authenticated_actor || '|' || operator_label order by app_id)
           from atum_private.app_registration_documents where manifest_digest in (:'digest_one', :'digest_two')),
  array['b1_registry_operator_one|one shared label', 'b1_registry_operator_two|one shared label'],
  'two logins, one label: each document carries its own login');
select is((select array_agg(authenticated_actor || '|' || operator_label order by app_id)
           from atum_private.app_registration_approvals where approval_id in (:'ap_one', :'ap_two')),
  array['b1_registry_operator_one|one shared label', 'b1_registry_operator_two|one shared label'],
  'two logins, one label: each approval carries its own login');
select is((select array_agg(authenticated_actor || '|' || operator_label order by app_id)
           from atum_private.app_registry_actions where action = 'icon_approve'
             and app_id in ('65100000-0000-4000-8000-000000000501', '65100000-0000-4000-8000-000000000502')),
  array['b1_registry_operator_one|one shared label', 'b1_registry_operator_two|one shared label'],
  'two logins, one label: each icon approval carries its own login');
select is((select array_agg(approved_by order by app_id) from atum.look_asset_approvals
           where canonical_sha256 in (:'icon_one', :'icon_two')),
  array['b1_registry_operator_one', 'b1_registry_operator_two'],
  'each icon''s publisher approval names the login that approved it');
select is((select array_agg(authenticated_actor || '|' || operator_label order by approval_id)
           from atum_private.app_registration_approval_withdrawals where approval_id in (:'ap_one', :'ap_two')),
  array['b1_registry_operator_one|one shared label', 'b1_registry_operator_two|one shared label'],
  'two logins, one label: each withdrawal carries its own login');

-- 15. app_registry_active: no implicit 100-row cap, and the catalog budget ------------------------
insert into atum.apps(id, slug, display_name, verification_tier)
select ('65100000-0000-4000-8001-' || lpad(n::text, 12, '0'))::uuid, 'zzb1app' || lpad(n::text, 3, '0'),
  'B1 Active ' || n, 'unverified' from generate_series(1, 101) n;
insert into atum.app_versions(id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
  manifest_digest, config_digest, status, conformance_status, conformance_evidence_digest)
select ('65100000-0000-4000-8002-' || lpad(n::text, 12, '0'))::uuid,
  ('65100000-0000-4000-8001-' || lpad(n::text, 12, '0'))::uuid, '1.0.0', 'remote', 'https://acme.example', 0,
  repeat('a', 64), repeat('b', 64), 'approved', 'passed', repeat('c', 64) from generate_series(1, 101) n;
update atum.apps a set active_version_id = ('65100000-0000-4000-8002-' || right(a.id::text, 12))::uuid, status = 'active'
where a.slug like 'zzb1app%';
select ok((select count(*) from atum.apps where status = 'active' and active_version_id is not null) > 100,
  'more than 100 active, pinned apps exist');
select is(jsonb_array_length(atum.app_registry_active()), 101,
  'app_registry_active returns 101 rows when more than 100 exist');
select is((select array_agg(e #>> '{app,slug}' order by ord) from jsonb_array_elements(atum.app_registry_active())
             with ordinality t(e, ord)),
  (select array_agg(e #>> '{app,slug}' order by e #>> '{app,slug}' collate "C")
   from jsonb_array_elements(atum.app_registry_active()) e),
  'app_registry_active is ordered by slug');
select is((select count(*)::integer from jsonb_array_elements(atum.app_registry_active()) e
           where e #>> '{app,status}' <> 'active' or e -> 'version' = 'null'::jsonb), 0,
  'app_registry_active lists only active apps with a pinned version');
select throws_ok(
  format($f$select atum.app_registry_approval_bind('pgtap operator', gen_random_uuid(), pg_temp.stmt(%L::jsonb), %L)$f$,
    jsonb_build_object('approval_id', :'ap4', 'generation', 4, 'supersedes', :'ap3', 'app_version_id', :'acme_v2'), :'sig'),
  'PT409', 'refused:catalog_budget', 'bind refuses a first activation that would exceed the 100-entry catalog');
select lives_ok(
  format($f$select atum.app_registry_approval_bind('pgtap operator', gen_random_uuid(), pg_temp.stmt(%L::jsonb), %L)$f$,
    jsonb_build_object('approval_id', gen_random_uuid(), 'generation', 2, 'supersedes', :'ap_live', 'slug', 'liveb1',
      'app_id', :'live', 'app_version_id', :'live_v1', 'manifest_digest', :'live_digest',
      'runtime_base_url', 'https://live.example', 'evidence_digest', repeat('e', 64)), :'sig'),
  'an already active, pinned app re-signs without consuming budget');

-- 16. A revoked app is terminal -----------------------------------------------------------------
select jsonb_build_object('appId', :'moon', 'specialist', jsonb_build_object('id', 'moon'), 'b1', 'revoked')::text as moon_doc \gset
select atum.app_registry_document_put('pgtap operator', :'moon', :'moon_doc') ->> 'manifest_digest' as moon_digest \gset
insert into atum.app_versions(id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
  manifest_digest, config_digest, status, conformance_status, conformance_evidence_digest)
values (:'moon_v', :'moon', '651.0.0-b1', 'remote', 'https://acme.example', 0, :'moon_digest', repeat('c', 64),
  'approved', 'passed', :'acme_evidence');
insert into atum_private.bot_api_apps(app_id, bot_id, access_revoked_at)
values (:'moon', :'moon', clock_timestamp())
on conflict (app_id) do update set access_revoked_at = clock_timestamp();
select throws_ok(
  format($f$select atum.app_registry_approval_bind('pgtap operator', gen_random_uuid(), pg_temp.stmt(%L::jsonb), %L)$f$,
    jsonb_build_object('approval_id', gen_random_uuid(), 'slug', 'moon', 'app_id', :'moon', 'app_version_id', :'moon_v',
      'manifest_digest', :'moon_digest',
      'generation', (select coalesce(max(generation), 0) + 1 from atum_private.app_registration_approvals where app_id = :'moon')),
    :'sig'),
  'PT409', 'refused:app_revoked', 'bind refuses an app whose Bot API access is revoked');
select throws_ok(
  format($f$select atum.app_registry_approval_require_current(gen_random_uuid(), %L, %L)$f$, :'moon_v', :'s1_sha'),
  'PT409', 'refused:app_revoked', 'require_current refuses an app whose Bot API access is revoked');

select * from finish();
rollback;
