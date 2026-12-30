-- 0651: Database-backed app registry authority
-- (Plug-and-Play Platform Architecture Wave B, Slice B1; plan sections 2.4, 2.7, 2.15).
--
-- B3 already reads look_assets_exist for content-addressed icons. B2 adds the
-- default-off resolver, B5 the promotion tool.
--
-- 1. Role `atum_app_registry_authority` (NOLOGIN NOINHERIT, the 0033 form) with schema
--    USAGE on `atum` only (the 0055 form). `service_role` is not a member.
-- 2. Seven registry tables in `atum_private` from plan 2.4, plus
--    `app_registry_actions`: the audit identity and per-operation idempotency for the
--    writes this migration makes to tables that predate it and have no actor columns
--    (`atum.apps`, `atum.app_versions`, the 0318 look tables).
--    Row security is enabled on all eight and every privilege is revoked from
--    public, anon, authenticated and service_role. Access is through functions only.
-- 3. Insert-only enforcement (UPDATE, DELETE and TRUNCATE refused) on documents,
--    approvals, withdrawals, evidence, promotion records and registry actions.
-- 4. A deferred constraint trigger that fails the COMMIT of any transaction holding an
--    `unsigned_rehearsal` promotion record (`unsigned_plan_cannot_commit`).
-- 5. Entry points, every one SECURITY DEFINER with an empty search_path, revoked from
--    public/anon/authenticated/service_role and then granted exactly:
--      service_role : app_registry_resolve, app_registry_active, look_assets_exist,
--                     app_agent_sources_read, app_catalog_placeholders_read
--      authority    : app_registry_reserve, app_registry_document_put/_get,
--                     app_registry_draft_put, app_registry_version_read,
--                     app_attestation_evidence_put/_get, app_registry_approval_withdraw,
--                     app_icon_approve, look_pack_restore, app_agent_sources_put,
--                     app_catalog_placeholders_put, app_promotion_record_append/_read/
--                     _by_operation
--      executor     : app_registry_approval_bind, app_registry_approval_require_current.
--                     No grant: only the function owner (the promotion transaction's
--                     login) can execute them.
--
-- Client-trust invariant (AGENTS.md 3.1): `authenticated_actor` is always `session_user`,
-- read inside the function after any `set role`; it is never an argument. `operator_label`
-- is a separate, unauthenticated label and authorizes nothing. Timestamps, generated ids,
-- digests and every approval column are computed by the server; the approval columns are
-- copied out of the parsed statement so a row cannot disagree with what was signed.
--
-- The database cannot verify Ed25519 or canonical JSON and does not try. It checks
-- content addresses and field equality against rows under lock. `declarations_digest`
-- is checked for shape only; the Shell recomputes it from `app_registry_resolve`.
--
-- Snapshot rule (P0-1): `app_registry_resolve` is one `language sql stable` statement and
-- calls only stable helpers, so every part of its result is read from one snapshot.
-- `atum.app_launch_declaration` and `atum.app_network_declaration` are VOLATILE and would
-- each take a fresh snapshot, so `served` inlines their queries. The guard below pins the
-- bodies that were inlined; pgTAP proves the output equal.
begin;
set local lock_timeout = '5s';

do $$
begin
  if md5((select prosrc from pg_proc where oid = 'atum.app_launch_declaration(uuid)'::regprocedure))
       is distinct from '7b5cc8ad5200a5059e4f8001c5c1a1d0'
    or md5((select prosrc from pg_proc where oid = 'atum.app_launch_declaration_pre_0400(uuid)'::regprocedure))
       is distinct from '08cf29d967df0232b2bb0cb44c8358a7'
    or md5((select prosrc from pg_proc where oid = 'atum.app_network_declaration(uuid)'::regprocedure))
       is distinct from 'dbdf6509ef87186d9402fec7d9a763e1'
    or md5((select prosrc from pg_proc where oid = 'atum.app_panel_declaration(uuid)'::regprocedure))
       is distinct from '27578042013920d98e9945cb8057a600' then
    raise exception '0651 refused: a served declaration function changed; re-inline it in app_registry_projection';
  end if;
end $$;

do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'atum_app_registry_authority') then
    create role atum_app_registry_authority nologin noinherit;
  elsif exists (select from pg_roles where rolname = 'atum_app_registry_authority'
          and (rolcanlogin or rolinherit or rolsuper or rolcreaterole or rolcreatedb or rolreplication or rolbypassrls))
    or exists (select from pg_auth_members m where m.member = 'atum_app_registry_authority'::regrole
          or (m.roleid = 'atum_app_registry_authority'::regrole
              and (m.set_option or m.inherit_option or not m.admin_option
                   or not exists (
                     select from pg_roles r
                     where r.oid = m.member
                       and (r.rolname = current_role or r.rolsuper
                            or (r.rolname = 'postgres' and r.rolcreaterole))
                   )))) then
    -- Cluster roles may survive a database reset or be shared across databases in one
    -- cluster (e.g. Supabase `postgres` migrating the main DB and `supabase_admin`
    -- replaying a disposable DB). Never give an existing login or any SET/INHERIT
    -- member our grants; allow only PG16+'s ADMIN-only creator record on the current
    -- role, a superuser, or Supabase's CREATEROLE `postgres` migration role.
    raise exception '0651 refused: unsafe existing atum_app_registry_authority';
  end if;
end $$;

-- Function EXECUTE is unusable without schema USAGE. Namespace resolution only: every
-- table stays revoked and only the functions granted at the end are executable.
grant usage on schema atum to atum_app_registry_authority;

-- ---------------------------------------------------------------------------
-- Tables (plan 2.4)
-- ---------------------------------------------------------------------------

create table atum_private.app_registration_documents(
  manifest_digest text primary key check (manifest_digest ~ '^[0-9a-f]{64}$'),
  app_id uuid not null references atum.apps(id) on delete restrict,
  document text not null check (octet_length(document) between 2 and 131072),
  authenticated_actor text not null,
  operator_label text check (operator_label is null or length(btrim(operator_label)) between 3 and 200),
  created_at timestamptz not null default clock_timestamp(),
  check (encode(sha256(convert_to(document, 'UTF8')), 'hex') = manifest_digest)
);

create table atum_private.app_registration_approvals(
  approval_id uuid primary key,
  operation_id uuid not null unique,
  app_id uuid not null references atum.apps(id) on delete restrict,
  app_version_id uuid not null,
  generation bigint not null check (generation > 0),
  supersedes uuid references atum_private.app_registration_approvals(approval_id),
  manifest_digest text not null references atum_private.app_registration_documents(manifest_digest),
  statement text not null check (octet_length(statement) between 2 and 4096),
  statement_sha256 text not null unique check (statement_sha256 ~ '^[0-9a-f]{64}$'),
  key_id text not null check (key_id ~ '^[A-Za-z0-9._-]{1,64}$'),
  signature text not null check (signature ~ '^[A-Za-z0-9_-]{85}[AQgw]$'),
  signer text not null,
  authenticated_actor text not null,
  operator_label text check (operator_label is null or length(btrim(operator_label)) between 3 and 200),
  created_at timestamptz not null default clock_timestamp(),
  unique (app_id, generation),
  foreign key (app_version_id, app_id) references atum.app_versions(id, app_id) on delete restrict,
  check (encode(sha256(convert_to(statement, 'UTF8')), 'hex') = statement_sha256)
);
create index app_registration_approvals_version
  on atum_private.app_registration_approvals(app_version_id, generation desc);

create table atum_private.app_registration_approval_withdrawals(
  approval_id uuid primary key references atum_private.app_registration_approvals(approval_id),
  -- Shared across every withdrawal of one multi-version revoke (Revision 3a). The one
  -- `stop` receipt per operation stays unique in app_promotion_records.
  operation_id uuid not null,
  reason text not null check (length(btrim(reason)) between 3 and 200),
  authenticated_actor text not null,
  operator_label text check (operator_label is null or length(btrim(operator_label)) between 3 and 200),
  withdrawn_at timestamptz not null default clock_timestamp()
);
create index app_registration_approval_withdrawals_operation
  on atum_private.app_registration_approval_withdrawals(operation_id);

create table atum_private.app_attestation_evidence(
  evidence_digest text primary key check (evidence_digest ~ '^[0-9a-f]{64}$'),
  app_id uuid not null references atum.apps(id) on delete restrict,
  record text not null check (octet_length(record) between 2 and 262144),
  authenticated_actor text not null,
  operator_label text check (operator_label is null or length(btrim(operator_label)) between 3 and 200),
  created_at timestamptz not null default clock_timestamp(),
  check (encode(sha256(convert_to(record, 'UTF8')), 'hex') = evidence_digest)
);

create table atum_private.app_agent_sources(
  app_id uuid primary key references atum.apps(id) on delete restrict,
  app_version_id uuid not null,
  sources jsonb not null check (jsonb_typeof(sources) = 'array' and octet_length(sources::text) <= 65536),
  authenticated_actor text not null,
  operator_label text check (operator_label is null or length(btrim(operator_label)) between 3 and 200),
  updated_at timestamptz not null default clock_timestamp(),
  foreign key (app_version_id, app_id) references atum.app_versions(id, app_id) on delete restrict
);

create table atum_private.app_catalog_placeholders(
  app_id uuid primary key,
  slug text not null unique check (slug ~ '^[a-z0-9][a-z0-9-]{1,62}$'),
  placeholder_version_id uuid not null unique,
  name jsonb not null,
  avatar_src text check (avatar_src ~ '^/(specialists/[A-Za-z0-9._-]{1,120}|api/matrix/v1/look-assets/[a-f0-9]{64})$'),
  authenticated_actor text not null,
  operator_label text check (operator_label is null or length(btrim(operator_label)) between 3 and 200),
  updated_at timestamptz not null default clock_timestamp()
);

create table atum_private.app_promotion_records(
  id uuid primary key default gen_random_uuid(),
  app_id uuid not null references atum.apps(id) on delete restrict,
  kind text not null check (kind in ('plan','rehearsal','unsigned_rehearsal','receipt','stop','open','look_pointer')),
  operation_id uuid,
  plan_sha256 text check (plan_sha256 ~ '^[0-9a-f]{64}$'),
  body jsonb not null check (octet_length(body::text) <= 1048576),
  authenticated_actor text not null,
  operator_label text check (operator_label is null or length(btrim(operator_label)) between 3 and 200),
  created_at timestamptz not null default clock_timestamp(),
  check (plan_sha256 is not null or kind in ('stop','look_pointer')),
  check (operation_id is not null or kind in ('plan','rehearsal','unsigned_rehearsal','look_pointer'))
);
create unique index app_promotion_records_operation
  on atum_private.app_promotion_records(operation_id) where kind in ('receipt','stop','open');
create unique index app_promotion_records_step
  on atum_private.app_promotion_records(operation_id, kind) where operation_id is not null;
create unique index app_promotion_records_plan
  on atum_private.app_promotion_records(plan_sha256) where kind = 'plan';
create index app_promotion_records_app
  on atum_private.app_promotion_records(app_id, created_at, id);

-- Audit identity and operation idempotency for writes to tables that predate the
-- registry. Not in plan 2.4's list: 2.15 requires `authenticated_actor` and
-- `operator_label` on app creation, drafts, icon approval and look restore, and those
-- rows live in tables with no such columns.
create table atum_private.app_registry_actions(
  id uuid primary key default gen_random_uuid(),
  action text not null check (action in ('app_reserve','draft_put','icon_approve','look_restore')),
  operation_id uuid,
  app_id uuid not null references atum.apps(id) on delete restrict,
  subject jsonb not null check (jsonb_typeof(subject) = 'object' and octet_length(subject::text) <= 8192),
  authenticated_actor text not null,
  operator_label text check (operator_label is null or length(btrim(operator_label)) between 3 and 200),
  created_at timestamptz not null default clock_timestamp(),
  check ((operation_id is not null) = (action in ('icon_approve','look_restore')))
);
create unique index app_registry_actions_operation
  on atum_private.app_registry_actions(operation_id) where operation_id is not null;
create index app_registry_actions_app
  on atum_private.app_registry_actions(app_id, created_at, id);

alter table atum_private.app_registration_documents enable row level security;
alter table atum_private.app_registration_approvals enable row level security;
alter table atum_private.app_registration_approval_withdrawals enable row level security;
alter table atum_private.app_attestation_evidence enable row level security;
alter table atum_private.app_agent_sources enable row level security;
alter table atum_private.app_catalog_placeholders enable row level security;
alter table atum_private.app_promotion_records enable row level security;
alter table atum_private.app_registry_actions enable row level security;

revoke all on
  atum_private.app_registration_documents,
  atum_private.app_registration_approvals,
  atum_private.app_registration_approval_withdrawals,
  atum_private.app_attestation_evidence,
  atum_private.app_agent_sources,
  atum_private.app_catalog_placeholders,
  atum_private.app_promotion_records,
  atum_private.app_registry_actions
  from public, anon, authenticated, service_role, atum_app_registry_authority;

-- ---------------------------------------------------------------------------
-- Insert-only enforcement and the commit-level unsigned-rehearsal guard
-- ---------------------------------------------------------------------------

create function atum_private.app_registry_insert_only() returns trigger
language plpgsql set search_path = '' as $$
begin
  raise exception 'app_registry_row_immutable' using errcode = '22023';
end $$;

do $$
declare t text;
begin
  foreach t in array array[
    'app_registration_documents','app_registration_approvals','app_registration_approval_withdrawals',
    'app_attestation_evidence','app_promotion_records','app_registry_actions'] loop
    execute format('create trigger %I before update or delete on atum_private.%I
      for each row execute function atum_private.app_registry_insert_only()', t || '_insert_only', t);
    execute format('create trigger %I before truncate on atum_private.%I
      for each statement execute function atum_private.app_registry_insert_only()', t || '_no_truncate', t);
  end loop;
end $$;

-- A plan with no approval may run the whole body and report its result, and can only
-- ever be rolled back: the row exists until COMMIT, where this fires.
create function atum_private.app_promotion_unsigned_cannot_commit() returns trigger
language plpgsql set search_path = '' as $$
begin
  raise exception 'unsigned_plan_cannot_commit' using errcode = '23514';
end $$;

create constraint trigger app_promotion_records_unsigned_cannot_commit
  after insert on atum_private.app_promotion_records
  deferrable initially deferred
  for each row when (new.kind = 'unsigned_rehearsal')
  execute function atum_private.app_promotion_unsigned_cannot_commit();

-- ---------------------------------------------------------------------------
-- Private helpers
-- ---------------------------------------------------------------------------

create function atum_private.app_registry_label(p_label text) returns text
language plpgsql stable set search_path = '' as $$
begin
  -- Shared by every writer. EXECUTE guards the immediate caller; independently
  -- check the original login even if another definer calls through to us.
  if session_user in ('anon','authenticated','service_role','authenticator')
    or not (pg_has_role(session_user, 'atum_app_registry_authority', 'SET')
        or pg_has_role(session_user, (select proowner from pg_proc
          where oid = 'atum_private.app_registry_label(text)'::regprocedure), 'USAGE')) then
    raise exception 'app_registry_operator_required' using errcode = '42501';
  end if;
  if p_label is not null and length(btrim(p_label)) not between 3 and 200 then
    raise exception 'app_registry_invalid:operator_label' using errcode = '22023';
  end if;
  return p_label;
end $$;

create function atum_private.app_registry_sha256(p_text text) returns text
language sql immutable set search_path = '' as $$
  select encode(sha256(convert_to(p_text, 'UTF8')), 'hex')
$$;

create function atum_private.app_registry_json_string(p_value jsonb, p_pattern text) returns boolean
language sql immutable set search_path = '' as $$
  select coalesce(jsonb_typeof(p_value) = 'string' and (p_value #>> '{}') ~ p_pattern, false)
$$;

-- A version's six declarations as immutable binding fields only, in the shape B0's
-- AppVersionDeclarationsSchema parses and in the promotion bodies' rendering
-- (scripts/sql/app-promote-body.sql). Enablement flags and timestamps are excluded.
create function atum_private.app_registry_declarations(p_app uuid, p_version uuid) returns jsonb
language sql stable set search_path = '' as $$
  select jsonb_build_object(
    'app_version_id', p_version,
    'return_uris', coalesce((
      select jsonb_agg(r.return_uri order by r.return_uri collate "C")
      from atum.app_claim_return_uris r
      where r.app_id = p_app and r.app_version_id = p_version), '[]'::jsonb),
    'lifecycle', (
      select jsonb_build_object(
        'issuer', e.issuer, 'audience', e.audience, 'delivery_url', e.delivery_url,
        'credential_id', e.credential_id,
        'accepted_profiles', coalesce((
          select jsonb_agg(ap order by ap collate "C") from unnest(e.accepted_profiles) ap), '[]'::jsonb))
      from atum.app_lifecycle_endpoints e
      where e.app_id = p_app and e.app_version_id = p_version),
    'launch', (
      select jsonb_build_object(
        'profile', l.launch_profile, 'path', l.path,
        'session_route_ids', to_jsonb(l.session_route_ids),
        'audience', l.approved_audience, 'embed', l.embed_host)
      from atum.app_launch_endpoints l
      where l.app_id = p_app and l.app_version_id = p_version),
    'network_origins', coalesce((
      select jsonb_agg(jsonb_build_object(
        'origin', o.origin,
        'kinds', coalesce((select jsonb_agg(k order by k collate "C") from unnest(o.kinds) k), '[]'::jsonb))
        order by o.origin collate "C")
      from atum.app_version_network_origins o
      where o.app_id = p_app and o.app_version_id = p_version), '[]'::jsonb),
    'action_capabilities', coalesce((
      select jsonb_agg(jsonb_build_object(
        'action_kind', c.action_kind, 'action_domain', c.action_domain,
        'executor_kind', c.executor_kind,
        'policy_expires_at', to_char(c.policy_expires_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'))
        order by c.action_kind collate "C")
      from atum.app_version_action_capabilities c
      where c.app_id = p_app and c.app_version_id = p_version), '[]'::jsonb),
    'panel', (
      select p.panel from atum.app_panels p
      where p.app_id = p_app and p.app_version_id = p_version))
$$;

-- The current (highest) approval generation of one version as its complete row, with its
-- withdrawal if any. Only the current generation is ever considered.
create function atum_private.app_registry_current_approval(p_app uuid, p_version uuid) returns jsonb
language sql stable set search_path = '' as $$
  select to_jsonb(ap) || jsonb_build_object('withdrawal', (
    select to_jsonb(w) from atum_private.app_registration_approval_withdrawals w
    where w.approval_id = ap.approval_id))
  from atum_private.app_registration_approvals ap
  where ap.app_id = p_app and ap.app_version_id = p_version
  order by ap.generation desc limit 1
$$;

-- One app's whole registry projection. STABLE, and calls only STABLE functions, so the
-- caller's single snapshot serves every part. `served` inlines the launch, network and
-- panel declaration functions' queries for that reason (see the header).
create function atum_private.app_registry_projection(a atum.apps) returns jsonb
language sql stable set search_path = '' as $$
  select jsonb_build_object(
    'app', to_jsonb(a),
    'version', (
      select to_jsonb(v) from atum.app_versions v
      where v.id = a.active_version_id and v.app_id = a.id),
    'document', (
      select d.document
      from atum.app_versions v
      join atum_private.app_registration_documents d on d.manifest_digest = v.manifest_digest and d.app_id = v.app_id
      where v.id = a.active_version_id and v.app_id = a.id),
    'declarations', case when a.active_version_id is null then null
      else atum_private.app_registry_declarations(a.id, a.active_version_id) end,
    'served', jsonb_build_object(
      'launch', (
        select jsonb_build_object(
            'endpoint_id', e.id, 'app_version_id', e.app_version_id, 'profile', e.profile,
            'path', e.path, 'session_route_ids', to_jsonb(e.session_route_ids),
            'declaration_digest', e.declaration_digest)
          || jsonb_build_object(
            'profile', e.launch_profile,
            'embed', case when e.embed_host
              then jsonb_build_object('profile', 'atum.panel/1', 'chrome', 'host') else null end)
        from atum.app_launch_endpoints e
        join atum.app_versions v
          on v.id = e.app_version_id and v.app_id = a.id
         and v.status = 'approved' and v.conformance_status = 'passed'
        where e.app_id = a.id and e.app_version_id = a.active_version_id and e.enabled
          and a.status = 'active'),
      'network', (
        select jsonb_build_object(
          'app_version_id', a.active_version_id,
          'network_origins', coalesce((
            select jsonb_agg(
              jsonb_build_object('origin', o.origin, 'kinds', to_jsonb(o.kinds)) order by o.origin)
            from atum.app_version_network_origins o
            where o.app_id = a.id and o.app_version_id = a.active_version_id), '[]'::jsonb))
        from atum.app_versions v
        where v.id = a.active_version_id and v.app_id = a.id
          and v.status = 'approved' and v.conformance_status = 'passed' and a.status = 'active'),
      'panel', (
        select jsonb_build_object('app_version_id', v.id, 'panel', p.panel)
        from atum.app_versions v
        join atum.app_panels p on p.app_id = a.id and p.app_version_id = v.id
        where v.id = a.active_version_id and v.app_id = a.id and a.status = 'active'
          and v.status = 'approved' and v.conformance_status = 'passed')),
    'approval', case when a.active_version_id is null then null
      else atum_private.app_registry_current_approval(a.id, a.active_version_id) end,
    'approval_generations', (
      select count(*) from atum_private.app_registration_approvals ap
      where ap.app_id = a.id and ap.app_version_id = a.active_version_id))
$$;

-- Strict shape of an atum.app-registration-approval/1 statement (plan 2.3). Returns the
-- parsed object or raises `refused:approval_statement_invalid:<key>`. Every statement the
-- Shell's AppRegistrationApprovalStatementSchema accepts passes; the native harness proves
-- that against the B0 vectors. Canonical form and the signature are the Shell's to verify.
create function atum_private.app_registry_statement(p_statement text) returns jsonb
language plpgsql immutable set search_path = '' as $$
declare
  s jsonb;
  keys constant text[] := array[
    'profile','environment','project','approval_id','generation','supersedes','key_id','signer',
    'origin','slug','app_id','app_version_id','manifest_digest','runtime_kind','runtime_base_url',
    'protocol_version','config_digest','declarations_digest','evidence_digest','review_digest','issued_at'];
  uuid_re constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
  hex_re constant text := '^[0-9a-f]{64}$';
  bad text;
begin
  if p_statement is null or octet_length(p_statement) not between 2 and 4096 then
    raise exception 'refused:approval_statement_invalid:size' using errcode = '22023';
  end if;
  begin
    s := p_statement::jsonb;
  exception when others then
    raise exception 'refused:approval_statement_invalid:json' using errcode = '22023';
  end;
  if p_statement is not json object with unique keys or not atum_private.json_keys_exact(s, keys, '{}'::text[]) then
    raise exception 'refused:approval_statement_invalid:keys' using errcode = '22023';
  end if;
  bad := case
    when s -> 'profile' is distinct from '"atum.app-registration-approval/1"'::jsonb then 'profile'
    when not atum_private.app_registry_json_string(s -> 'environment', '^atum-(prod|nonprod)$') then 'environment'
    when not atum_private.app_registry_json_string(s -> 'project', '^[a-z0-9][a-z0-9-]{2,62}$') then 'project'
    when not atum_private.app_registry_json_string(s -> 'approval_id', uuid_re) then 'approval_id'
    when atum_private.json_int(s -> 'generation', 1, 9007199254740991) is null then 'generation'
    when not (s -> 'supersedes' = 'null'::jsonb
      or atum_private.app_registry_json_string(s -> 'supersedes', uuid_re)) then 'supersedes'
    when not atum_private.app_registry_json_string(s -> 'key_id', '^[A-Za-z0-9._-]{1,64}$') then 'key_id'
    when not atum_private.app_registry_json_string(s -> 'signer', '^[a-z0-9][a-z0-9._@-]{2,127}$') then 'signer'
    when not atum_private.app_registry_json_string(s -> 'origin', '^(legacy_backfill|operator|submission)$') then 'origin'
    when not atum_private.app_registry_json_string(s -> 'slug', '^[a-z][a-z0-9_-]{0,63}$') then 'slug'
    when not atum_private.app_registry_json_string(s -> 'app_id', uuid_re) then 'app_id'
    when not atum_private.app_registry_json_string(s -> 'app_version_id', uuid_re) then 'app_version_id'
    when not atum_private.app_registry_json_string(s -> 'manifest_digest', hex_re) then 'manifest_digest'
    when not atum_private.app_registry_json_string(s -> 'runtime_kind', '^(remote|internal)$') then 'runtime_kind'
    when not (s -> 'runtime_base_url' = 'null'::jsonb or jsonb_typeof(s -> 'runtime_base_url') = 'string')
      or ((s ->> 'runtime_kind') = 'internal') <> (s -> 'runtime_base_url' = 'null'::jsonb) then 'runtime_base_url'
    -- B0's stored spelling rules (0025 plus Cc and backslash). WHATWG URL
    -- parsing, like canonical JSON, remains with the Shell.
    when s ->> 'runtime_kind' = 'remote' and (
      char_length(s ->> 'runtime_base_url') not between 8 and 2048
      or s ->> 'runtime_base_url' ~ '[?#@[:space:][:cntrl:]\\]'
      or s ->> 'runtime_base_url' !~ '^(https://[^/]|http://(localhost|127\.0\.0\.1|\[::1\])(:[0-9]{1,5})?(/|$))'
      or s ->> 'runtime_base_url' ~ '^https://(localhost([:/]|$)|127\.|10\.|169\.254\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.|\[)'
    ) then 'runtime_base_url'
    when atum_private.json_int(s -> 'protocol_version', 0, 32767) is null then 'protocol_version'
    when not atum_private.app_registry_json_string(s -> 'config_digest', hex_re) then 'config_digest'
    when not atum_private.app_registry_json_string(s -> 'declarations_digest', hex_re) then 'declarations_digest'
    when not atum_private.app_registry_json_string(s -> 'evidence_digest', hex_re) then 'evidence_digest'
    when not (s -> 'review_digest' = 'null'::jsonb
      or atum_private.app_registry_json_string(s -> 'review_digest', hex_re))
      or ((s ->> 'origin') = 'legacy_backfill') <> (s -> 'review_digest' = 'null'::jsonb) then 'review_digest'
    when not atum_private.app_registry_json_string(s -> 'issued_at',
      '^[0-9]{4}-[0-9]{2}-[0-9]{2}T([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9]Z$')
      -- ISO year zero is a leap year; PostgreSQL dates have no year zero.
      or not pg_input_is_valid(regexp_replace(left(s ->> 'issued_at', 10), '^0000-', '2000-'), 'pg_catalog.date')
      then 'issued_at'
  end;
  if bad is not null then
    raise exception 'refused:approval_statement_invalid:%', bad using errcode = '22023';
  end if;
  return s;
end $$;

-- An app whose Bot API access was revoked is terminal (plan 2.8).
create function atum_private.app_registry_require_not_revoked(p_app uuid) returns void
language plpgsql stable set search_path = '' as $$
begin
  if exists (select 1 from atum_private.bot_api_apps b
             where b.app_id = p_app and b.access_revoked_at is not null) then
    raise exception 'refused:app_revoked' using errcode = 'PT409';
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- Reads for the Shell (service_role)
-- ---------------------------------------------------------------------------

create function atum.app_registry_resolve(p_slug text) returns jsonb
language sql stable security definer set search_path = '' as $$
  select atum_private.app_registry_projection(a) from atum.apps a where a.slug = p_slug
$$;

-- One jsonb value, so no row cap applies between the database and the reader. At most
-- 101 entries: the reader can tell 100 from more.
create function atum.app_registry_active() returns jsonb
language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(p.entry order by p.slug collate "C"), '[]'::jsonb)
  from (
    select a.slug, atum_private.app_registry_projection(a) as entry
    from atum.apps a
    where a.status = 'active' and a.active_version_id is not null
    order by a.slug collate "C"
    limit 101
  ) p
$$;

-- One entry per stored digest; a digest the store does not hold is absent. `approvals`
-- lists approved publisher rows only (0318 also keeps pending rows; those are not grants).
create function atum.look_assets_exist(p_sha256 text[]) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if p_sha256 is null or coalesce(array_ndims(p_sha256), 1) <> 1 or cardinality(p_sha256) > 128 then
    raise exception 'app_registry_invalid:look_asset_digests' using errcode = '22023';
  end if;
  return (
    select coalesce(jsonb_agg(jsonb_build_object(
      'sha256', a.sha256, 'mime', a.mime, 'bytes', a.byte_size,
      'approvals', coalesce((
        select jsonb_agg(jsonb_build_object('publisher_kind', p.publisher_kind, 'app_id', p.app_id)
          order by p.publisher_kind, p.app_id)
        from atum.look_asset_approvals p
        where p.canonical_sha256 = a.sha256 and p.approved_at is not null), '[]'::jsonb))
      order by a.sha256), '[]'::jsonb)
    from atum.look_assets a
    where a.sha256 = any (p_sha256) and a.stored_at is not null);
end $$;

create function atum.app_agent_sources_read() returns jsonb
language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'app_id', s.app_id, 'app_version_id', s.app_version_id, 'sources', s.sources,
    'updated_at', s.updated_at) order by s.app_id), '[]'::jsonb)
  from atum_private.app_agent_sources s
$$;

create function atum.app_catalog_placeholders_read() returns jsonb
language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'app_id', p.app_id, 'slug', p.slug, 'placeholder_version_id', p.placeholder_version_id,
    'name', p.name, 'avatar_src', p.avatar_src, 'updated_at', p.updated_at)
    order by p.slug collate "C"), '[]'::jsonb)
  from atum_private.app_catalog_placeholders p
$$;

-- ---------------------------------------------------------------------------
-- Authority: reservation, documents, drafts, evidence
-- ---------------------------------------------------------------------------

create function atum.app_registry_reserve(p_operator_label text, p_app_id uuid, p_slug text, p_display_name text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  label text := atum_private.app_registry_label(p_operator_label);
  existing atum.apps;
begin
  if p_app_id is null or p_slug is null or p_slug !~ '^[a-z][a-z0-9]{1,62}$'
    or p_display_name is null or char_length(btrim(p_display_name)) not between 1 and 80 then
    raise exception 'app_registry_invalid:reservation' using errcode = '22023';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.app-registry:reserve', 0));
  select * into existing from atum.apps where id = p_app_id;
  if found then
    if existing.slug = p_slug and existing.display_name = p_display_name then
      return jsonb_build_object('app_id', existing.id, 'slug', existing.slug, 'status', existing.status,
        'active_version_id', existing.active_version_id, 'replayed', true);
    end if;
    raise exception 'refused:reservation_conflict' using errcode = 'PT409';
  end if;
  if exists (select 1 from atum.apps where slug = p_slug)
    or exists (select 1 from atum.app_versions where id = p_app_id)
    or exists (select 1 from atum_private.app_catalog_placeholders p
               where p.placeholder_version_id = p_app_id or (p.slug = p_slug) <> (p.app_id = p_app_id)) then
    raise exception 'refused:reservation_conflict' using errcode = 'PT409';
  end if;
  insert into atum.apps(id, slug, display_name, verification_tier, status, disabled_reason)
  values (p_app_id, p_slug, p_display_name, 'unverified', 'disabled', 'registry_reserved');
  insert into atum_private.app_registry_actions(action, app_id, subject, authenticated_actor, operator_label)
  values ('app_reserve', p_app_id,
    jsonb_build_object('slug', p_slug, 'display_name', p_display_name), session_user, label);
  return jsonb_build_object('app_id', p_app_id, 'slug', p_slug, 'status', 'disabled',
    'active_version_id', null, 'replayed', false);
end $$;

-- Stores the public projection text by its content address. `p_expected_digest`, when
-- given, pins the write to the digest the caller reviewed: bytes that changed anywhere
-- between the reviewer and the database are refused, never stored under another address.
create function atum.app_registry_document_put(
  p_operator_label text, p_app uuid, p_document text, p_expected_digest text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  label text := atum_private.app_registry_label(p_operator_label);
  target atum.apps;
  doc jsonb;
  digest text;
  stored atum_private.app_registration_documents;
  inserted integer;
begin
  if p_app is null or p_document is null or octet_length(p_document) not between 2 and 131072 then
    raise exception 'app_registry_invalid:document' using errcode = '22023';
  end if;
  begin
    doc := p_document::jsonb;
  exception when others then
    raise exception 'app_registry_invalid:document' using errcode = '22023';
  end;
  if p_document is not json object with unique keys then
    raise exception 'app_registry_invalid:document' using errcode = '22023';
  end if;
  select * into target from atum.apps where id = p_app for share;
  if not found then
    raise exception 'refused:app_missing' using errcode = 'P0002';
  end if;
  -- Private agent-source declarations are separately trusted host data (app_agent_sources).
  if jsonb_path_exists(doc, '$.**.agentSources') then
    raise exception 'refused:document_private_field' using errcode = '22023';
  end if;
  if not coalesce(jsonb_typeof(doc -> 'appId') = 'string' and doc ->> 'appId' = target.id::text
    and jsonb_typeof(doc #> '{specialist,id}') = 'string' and doc #>> '{specialist,id}' = target.slug, false) then
    raise exception 'refused:document_identity_mismatch' using errcode = '22023';
  end if;
  digest := atum_private.app_registry_sha256(p_document);
  if p_expected_digest is not null and p_expected_digest is distinct from digest then
    raise exception 'refused:document_digest_mismatch' using errcode = '22023';
  end if;
  insert into atum_private.app_registration_documents(manifest_digest, app_id, document, authenticated_actor, operator_label)
  values (digest, p_app, p_document, session_user, label)
  on conflict (manifest_digest) do nothing;
  get diagnostics inserted = row_count;
  select * into stored from atum_private.app_registration_documents where manifest_digest = digest;
  return jsonb_build_object('manifest_digest', stored.manifest_digest, 'app_id', stored.app_id,
    'bytes', octet_length(stored.document), 'created_at', stored.created_at, 'replayed', inserted = 0);
end $$;

create function atum.app_registry_document_get(p_digest text) returns jsonb
language sql stable security definer set search_path = '' as $$
  select to_jsonb(d) from atum_private.app_registration_documents d where d.manifest_digest = p_digest
$$;

-- Creates exactly the source draft a first activation accepts
-- (scripts/sql/app-promote-first-body.sql, the `source_draft` comparison). The server
-- fixes status, conformance_status, runtime_kind and protocol_version.
create function atum.app_registry_draft_put(p_operator_label text, p_app uuid, p_draft jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  label text := atum_private.app_registry_label(p_operator_label);
  target atum.apps;
  existing atum.app_versions;
  draft_id uuid;
  inserted atum.app_versions;
begin
  if p_app is null or p_draft is null
    or not atum_private.json_keys_exact(p_draft,
      array['id','version','runtime_base_url','manifest_digest','config_digest'], '{}'::text[])
    or not atum_private.app_registry_json_string(p_draft -> 'id',
      '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$')
    or jsonb_typeof(p_draft -> 'version') <> 'string'
    or jsonb_typeof(p_draft -> 'runtime_base_url') <> 'string'
    or not atum_private.app_registry_json_string(p_draft -> 'manifest_digest', '^[0-9a-f]{64}$')
    or not atum_private.app_registry_json_string(p_draft -> 'config_digest', '^[0-9a-f]{64}$') then
    raise exception 'app_registry_invalid:draft' using errcode = '22023';
  end if;
  draft_id := (p_draft ->> 'id')::uuid;
  perform pg_advisory_xact_lock(hashtextextended('atum.app-registry:reserve', 0));
  select * into target from atum.apps where id = p_app for update;
  if not found then
    raise exception 'refused:app_missing' using errcode = 'P0002';
  end if;
  if target.status <> 'disabled' or target.active_version_id is not null then
    raise exception 'refused:draft_app_not_disabled_unpinned' using errcode = 'PT409';
  end if;
  select * into existing from atum.app_versions where id = draft_id;
  if found then
    if existing.app_id = p_app and existing.version = p_draft ->> 'version'
      and existing.runtime_kind = 'remote' and existing.runtime_base_url = p_draft ->> 'runtime_base_url'
      and existing.protocol_version = 0 and existing.manifest_digest = p_draft ->> 'manifest_digest'
      and existing.config_digest = p_draft ->> 'config_digest' and existing.status = 'draft'
      and existing.conformance_status = 'untested' and existing.first_activated_at is null then
      return jsonb_build_object('version', to_jsonb(existing), 'replayed', true);
    end if;
    raise exception 'refused:draft_conflict' using errcode = 'PT409';
  end if;
  if not exists (select 1 from atum_private.app_registration_documents d
                 where d.manifest_digest = p_draft ->> 'manifest_digest' and d.app_id = p_app) then
    raise exception 'refused:document_missing' using errcode = 'P0002';
  end if;
  if exists (select 1 from atum.app_versions v where v.app_id = p_app and v.version = p_draft ->> 'version')
    or exists (select 1 from atum.apps a where a.id = draft_id)
    or exists (select 1 from atum_private.app_catalog_placeholders p
               where p.placeholder_version_id = draft_id or p.app_id = draft_id) then
    raise exception 'refused:draft_conflict' using errcode = 'PT409';
  end if;
  insert into atum.app_versions(id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
    manifest_digest, config_digest, status, conformance_status)
  values (draft_id, p_app, p_draft ->> 'version', 'remote', p_draft ->> 'runtime_base_url', 0,
    p_draft ->> 'manifest_digest', p_draft ->> 'config_digest', 'draft', 'untested')
  returning * into inserted;
  insert into atum_private.app_registry_actions(action, app_id, subject, authenticated_actor, operator_label)
  values ('draft_put', p_app, p_draft, session_user, label);
  return jsonb_build_object('version', to_jsonb(inserted), 'replayed', false);
end $$;

-- By version, whether or not it is active: staging, draft readback, look validation, rollback.
create function atum.app_registry_version_read(p_app_version uuid) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'app', jsonb_build_object('id', a.id, 'slug', a.slug, 'status', a.status,
      'active_version_id', a.active_version_id),
    'version', to_jsonb(v),
    'document_stored', exists (
      select 1 from atum_private.app_registration_documents d
      where d.manifest_digest = v.manifest_digest and d.app_id = v.app_id),
    'declarations', atum_private.app_registry_declarations(v.app_id, v.id),
    'approval', atum_private.app_registry_current_approval(v.app_id, v.id),
    'approval_generations', (
      select count(*) from atum_private.app_registration_approvals ap
      where ap.app_id = v.app_id and ap.app_version_id = v.id))
  from atum.app_versions v join atum.apps a on a.id = v.app_id
  where v.id = p_app_version
$$;

create function atum.app_attestation_evidence_put(
  p_operator_label text, p_app uuid, p_record text, p_expected_digest text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  label text := atum_private.app_registry_label(p_operator_label);
  digest text;
  stored atum_private.app_attestation_evidence;
  inserted integer;
begin
  if p_app is null or p_record is null or octet_length(p_record) not between 2 and 262144 then
    raise exception 'app_registry_invalid:evidence' using errcode = '22023';
  end if;
  if not exists (select 1 from atum.apps where id = p_app) then
    raise exception 'refused:app_missing' using errcode = 'P0002';
  end if;
  digest := atum_private.app_registry_sha256(p_record);
  if p_expected_digest is not null and p_expected_digest is distinct from digest then
    raise exception 'refused:evidence_digest_mismatch' using errcode = '22023';
  end if;
  insert into atum_private.app_attestation_evidence(evidence_digest, app_id, record, authenticated_actor, operator_label)
  values (digest, p_app, p_record, session_user, label)
  on conflict (evidence_digest) do nothing;
  get diagnostics inserted = row_count;
  select * into stored from atum_private.app_attestation_evidence where evidence_digest = digest;
  if stored.app_id <> p_app then
    raise exception 'refused:evidence_app_mismatch' using errcode = 'PT409';
  end if;
  return jsonb_build_object('evidence_digest', stored.evidence_digest, 'app_id', stored.app_id,
    'bytes', octet_length(stored.record), 'created_at', stored.created_at, 'replayed', inserted = 0);
end $$;

create function atum.app_attestation_evidence_get(p_digest text) returns jsonb
language sql stable security definer set search_path = '' as $$
  select to_jsonb(e) from atum_private.app_attestation_evidence e where e.evidence_digest = p_digest
$$;

-- ---------------------------------------------------------------------------
-- Approvals
-- ---------------------------------------------------------------------------

-- Executor only. Called inside the promotion transaction after the successor and its
-- declarations exist and before the pin moves.
create function atum.app_registry_approval_bind(
  p_operator_label text, p_operation uuid, p_statement text, p_signature text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  label text := atum_private.app_registry_label(p_operator_label);
  s jsonb;
  target atum.apps;
  ver atum.app_versions;
  prior atum_private.app_registration_approvals;
  bound atum_private.app_registration_approvals;
  current_id uuid;
  mismatch text;
begin
  if p_operation is null then
    raise exception 'app_registry_invalid:operation' using errcode = '22023';
  end if;
  if not has_function_privilege(session_user, 'atum.app_registry_approval_bind(text,uuid,text,text)', 'EXECUTE') then
    raise exception 'app_registry_executor_required' using errcode = '42501';
  end if;
  s := atum_private.app_registry_statement(p_statement);
  -- Exactly 64 bytes in canonical unpadded base64url (four unused low bits).
  if p_signature is null or p_signature !~ '^[A-Za-z0-9_-]{85}[AQgw]$' then
    raise exception 'refused:approval_signature_invalid' using errcode = '22023';
  end if;

  select * into target from atum.apps where id = (s ->> 'app_id')::uuid for update;
  if not found then
    raise exception 'refused:approval_mismatch:app_id' using errcode = '22023';
  end if;

  -- Idempotency belongs to the operation: the same operation with the same signed text
  -- returns the original row, whatever has been bound or withdrawn since.
  perform pg_advisory_xact_lock(hashtextextended('atum.app-registry:operation:' || p_operation, 0));
  select * into prior from atum_private.app_registration_approvals where operation_id = p_operation;
  if found then
    if prior.statement = p_statement and prior.signature = p_signature then
      return to_jsonb(prior) || jsonb_build_object('replayed', true);
    end if;
    raise exception 'refused:operation_conflict' using errcode = 'PT409';
  end if;

  if exists (select from atum_private.app_promotion_records r where r.operation_id = p_operation
        and (r.app_id <> target.id or r.kind in ('receipt','stop','open')
          or (r.plan_sha256 is not null and s ->> 'origin' = 'operator' and r.plan_sha256 <> s ->> 'review_digest')))
    or exists (select from atum_private.app_registration_approval_withdrawals where operation_id = p_operation) then
    raise exception 'refused:operation_conflict' using errcode = 'PT409';
  end if;
  select * into ver from atum.app_versions where id = (s ->> 'app_version_id')::uuid for update;
  if not found or ver.app_id <> target.id then
    raise exception 'refused:approval_mismatch:app_version_id' using errcode = '22023';
  end if;

  mismatch := case
    when s ->> 'slug' is distinct from target.slug then 'slug'
    when s ->> 'manifest_digest' is distinct from ver.manifest_digest then 'manifest_digest'
    when s ->> 'runtime_kind' is distinct from ver.runtime_kind then 'runtime_kind'
    when s ->> 'runtime_base_url' is distinct from ver.runtime_base_url then 'runtime_base_url'
    when (s ->> 'protocol_version')::integer is distinct from ver.protocol_version then 'protocol_version'
    when s ->> 'config_digest' is distinct from ver.config_digest then 'config_digest'
    when s ->> 'evidence_digest' is distinct from ver.conformance_evidence_digest then 'evidence_digest'
  end;
  if mismatch is not null then
    raise exception 'refused:approval_mismatch:%', mismatch using errcode = '22023';
  end if;
  if ver.status <> 'approved' or ver.conformance_status <> 'passed' then
    raise exception 'refused:approval_version_not_approved' using errcode = 'PT409';
  end if;
  -- The stored document is the bytes this digest names, for this app and this slug.
  if not exists (
    select 1 from atum_private.app_registration_documents d
    where d.manifest_digest = ver.manifest_digest and d.app_id = target.id
      and (d.document::jsonb) ->> 'appId' = target.id::text
      and (d.document::jsonb) #>> '{specialist,id}' = target.slug) then
    raise exception 'refused:document_missing' using errcode = 'P0002';
  end if;
  perform atum_private.app_registry_require_not_revoked(target.id);

  if (s ->> 'generation')::bigint is distinct from (
    select coalesce(max(ap.generation), 0) + 1
    from atum_private.app_registration_approvals ap where ap.app_id = target.id) then
    raise exception 'refused:approval_generation' using errcode = 'PT409';
  end if;
  select ap.approval_id into current_id
  from atum_private.app_registration_approvals ap
  where ap.app_id = target.id and ap.app_version_id = ver.id
  order by ap.generation desc limit 1;
  if nullif(s ->> 'supersedes', '')::uuid is distinct from current_id then
    raise exception 'refused:approval_supersedes' using errcode = 'PT409';
  end if;
  if exists (
    select 1 from atum_private.app_registration_approvals ap
    where ap.approval_id = (s ->> 'approval_id')::uuid
       or ap.statement_sha256 = atum_private.app_registry_sha256(p_statement)) then
    raise exception 'refused:approval_reused' using errcode = 'PT409';
  end if;

  -- A first activation adds one entry to a catalog whose wire holds 100 (plan 2.5).
  if not (target.status = 'active' and target.active_version_id is not null) then
    perform pg_advisory_xact_lock(hashtextextended('atum.app-registry:catalog-budget', 0));
    if (select count(*) from atum.apps a
        where a.status = 'active' and a.active_version_id is not null and a.id <> target.id)
       + (select count(*) from atum_private.app_catalog_placeholders) + 1 > 100 then
      raise exception 'refused:catalog_budget' using errcode = 'PT409';
    end if;
  end if;

  insert into atum_private.app_registration_approvals(
    approval_id, operation_id, app_id, app_version_id, generation, supersedes, manifest_digest,
    statement, statement_sha256, key_id, signature, signer, authenticated_actor, operator_label)
  values (
    (s ->> 'approval_id')::uuid, p_operation, (s ->> 'app_id')::uuid, (s ->> 'app_version_id')::uuid,
    (s ->> 'generation')::bigint, nullif(s ->> 'supersedes', '')::uuid, s ->> 'manifest_digest',
    p_statement, atum_private.app_registry_sha256(p_statement), s ->> 'key_id', p_signature,
    s ->> 'signer', session_user, label)
  returning * into bound;
  return to_jsonb(bound) || jsonb_build_object('replayed', false);
end $$;

-- Executor only. Inserts nothing. Used where a version already has its approval:
-- reactivating a rolled-back version, and a rollback's target.
create function atum.app_registry_approval_require_current(
  p_operation uuid, p_app_version uuid, p_statement_sha256 text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  ver atum.app_versions;
  current_row atum_private.app_registration_approvals;
begin
  if p_operation is null or p_app_version is null or p_statement_sha256 is null
    or p_statement_sha256 !~ '^[0-9a-f]{64}$' then
    raise exception 'app_registry_invalid:require_current' using errcode = '22023';
  end if;
  select * into ver from atum.app_versions where id = p_app_version;
  if not found then
    raise exception 'refused:approval_missing' using errcode = 'P0002';
  end if;
  perform 1 from atum.apps where id = ver.app_id for update;
  perform 1 from atum.app_versions where id = ver.id for update;
  perform atum_private.app_registry_require_not_revoked(ver.app_id);
  select * into current_row from atum_private.app_registration_approvals ap
  where ap.app_id = ver.app_id and ap.app_version_id = ver.id
  order by ap.generation desc limit 1;
  if not found then
    raise exception 'refused:approval_missing' using errcode = 'P0002';
  end if;
  if current_row.statement_sha256 <> p_statement_sha256 then
    raise exception 'refused:approval_not_current' using errcode = 'PT409';
  end if;
  if exists (select 1 from atum_private.app_registration_approval_withdrawals w
             where w.approval_id = current_row.approval_id) then
    raise exception 'refused:approval_withdrawn' using errcode = 'PT409';
  end if;
  return to_jsonb(current_row) || jsonb_build_object('operation_id', p_operation);
end $$;

-- One row per approval, so withdrawal is monotone. One operation may withdraw many
-- approvals (a multi-version revoke) and may meet one that is already withdrawn; neither
-- conflicts, and a replay returns the stored row.
create function atum.app_registry_approval_withdraw(
  p_operator_label text, p_operation uuid, p_approval uuid, p_reason text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  label text := atum_private.app_registry_label(p_operator_label);
  target atum_private.app_registration_approvals;
  stored atum_private.app_registration_approval_withdrawals;
  inserted integer;
begin
  if p_operation is null or p_approval is null
    or p_reason is null or length(btrim(p_reason)) not between 3 and 200 then
    raise exception 'app_registry_invalid:withdrawal' using errcode = '22023';
  end if;
  select * into target from atum_private.app_registration_approvals where approval_id = p_approval;
  if not found then
    raise exception 'refused:approval_missing' using errcode = 'P0002';
  end if;
  perform 1 from atum.apps where id = target.app_id for update;
  -- A revoke can span versions, but never different apps or reasons. Keep the
  -- first withdrawal intact when a *different* revoke encounters it (§2.8).
  perform pg_advisory_xact_lock(hashtextextended('atum.app-registry:operation:' || p_operation, 0));
  if exists (select from atum_private.app_registration_approval_withdrawals w
             join atum_private.app_registration_approvals ap using (approval_id)
             where w.operation_id = p_operation and (ap.app_id <> target.app_id or w.reason <> p_reason))
    or exists (select from atum_private.app_registration_approvals where operation_id = p_operation)
    or exists (select from atum_private.app_promotion_records r where r.operation_id = p_operation
               and (r.app_id <> target.app_id or r.kind in ('receipt','open')
                 or (r.kind = 'stop' and not exists (select from atum_private.app_registration_approval_withdrawals
                                                     where approval_id = p_approval)))) then
    raise exception 'refused:operation_conflict' using errcode = 'PT409';
  end if;
  insert into atum_private.app_registration_approval_withdrawals(
    approval_id, operation_id, reason, authenticated_actor, operator_label)
  values (p_approval, p_operation, p_reason, session_user, label)
  on conflict (approval_id) do nothing;
  get diagnostics inserted = row_count;
  select * into stored from atum_private.app_registration_approval_withdrawals where approval_id = p_approval;
  return to_jsonb(stored) || jsonb_build_object('already_withdrawn', inserted = 0);
end $$;

-- ---------------------------------------------------------------------------
-- Icons and looks (plan 2.7)
-- ---------------------------------------------------------------------------

-- The standalone icon approval: the asset row, its variant and its publisher approval in
-- one transaction, so a digest is never stored and unapproved.
create function atum.app_icon_approve(p_operator_label text, p_operation uuid, p_app uuid, p_asset jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  label text := atum_private.app_registry_label(p_operator_label);
  prior atum_private.app_registry_actions;
  subject jsonb;
  existing atum.look_assets;
  digest text;
  bytes bigint;
  width bigint;
  height bigint;
begin
  if p_operation is null or p_app is null or p_asset is null
    or not atum_private.json_keys_exact(p_asset, array['sha256','mime','bytes','width','height'], '{}'::text[])
    or not atum_private.app_registry_json_string(p_asset -> 'sha256', '^[a-f0-9]{64}$')
    or jsonb_typeof(p_asset -> 'mime') <> 'string' then
    raise exception 'app_registry_invalid:icon' using errcode = '22023';
  end if;
  digest := p_asset ->> 'sha256';
  bytes := atum_private.json_int(p_asset -> 'bytes', 1, 1500000);
  width := atum_private.json_int(p_asset -> 'width', 1, 4096);
  height := atum_private.json_int(p_asset -> 'height', 1, 4096);
  if bytes is null or width is null or height is null then
    raise exception 'app_registry_invalid:icon' using errcode = '22023';
  end if;
  if p_asset ->> 'mime' <> 'image/png' then
    raise exception 'refused:icon_not_png' using errcode = '22023';
  end if;
  if width <> height then
    raise exception 'refused:icon_not_square' using errcode = '22023';
  end if;
  if bytes > 131072 then
    raise exception 'refused:icon_too_large' using errcode = '22023';
  end if;
  perform 1 from atum.apps where id = p_app for update;
  if not found then
    raise exception 'refused:app_missing' using errcode = 'P0002';
  end if;
  subject := p_asset || jsonb_build_object('app_id', p_app);
  select * into prior from atum_private.app_registry_actions where operation_id = p_operation;
  if found then
    if prior.action = 'icon_approve' and prior.subject = subject then
      return jsonb_build_object('sha256', digest, 'app_id', p_app, 'approved', true, 'replayed', true);
    end if;
    raise exception 'refused:operation_conflict' using errcode = 'PT409';
  end if;

  insert into atum.look_assets(sha256, mime, byte_size, width, height, storage_path, approved_by, approved_at, stored_at)
  values (digest, 'image/png', bytes, width, height, digest, session_user, clock_timestamp(), clock_timestamp())
  on conflict (sha256) do nothing;
  select * into existing from atum.look_assets where sha256 = digest for update;
  if existing.mime <> 'image/png' or existing.byte_size <> bytes
    or existing.width <> width or existing.height <> height then
    raise exception 'look_asset_digest_conflict' using errcode = 'PT409';
  end if;
  update atum.look_assets
     set stored_at = coalesce(stored_at, clock_timestamp()),
         approved_by = coalesce(approved_by, session_user),
         approved_at = coalesce(approved_at, clock_timestamp())
   where sha256 = digest;
  insert into atum.look_asset_variants(canonical_sha256, sha256, kind, variant_use)
  values (digest, digest, 'raster', 'full')
  on conflict (canonical_sha256, sha256) do nothing;
  if not exists (select 1 from atum.look_asset_variants
                 where canonical_sha256 = digest and sha256 = digest and kind = 'raster' and variant_use = 'full') then
    raise exception 'look_asset_digest_conflict' using errcode = 'PT409';
  end if;
  insert into atum.look_asset_approvals(canonical_sha256, publisher_kind, app_id, approved_by, approved_at)
  values (digest, 'app', p_app, session_user, clock_timestamp())
  on conflict (canonical_sha256, publisher_kind, coalesce(app_id, '00000000-0000-0000-0000-000000000000'::uuid))
  do update set approved_by = excluded.approved_by, approved_at = excluded.approved_at
  where atum.look_asset_approvals.approved_at is null;
  insert into atum_private.app_registry_actions(action, operation_id, app_id, subject, authenticated_actor, operator_label)
  values ('icon_approve', p_operation, p_app, subject, session_user, label);
  return jsonb_build_object('sha256', digest, 'app_id', p_app, 'approved', true, 'replayed', false);
end $$;

-- The checked restore. The pointer moves only to a version of the same pack that is still
-- published and whose assets are all stored, and only from the pointer the caller expects.
-- With no restore version, the look captured before the promotion must have been none
-- (the app's latest `look_pointer` record), and the current version is withdrawn.
create function atum.look_pack_restore(
  p_operator_label text, p_operation uuid, p_pack uuid, p_expected_current integer, p_restore_version integer)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  label text := atum_private.app_registry_label(p_operator_label);
  pack atum.look_packs;
  prior atum_private.app_registry_actions;
  subject jsonb;
  captured jsonb;
begin
  if p_operation is null or p_pack is null then
    raise exception 'app_registry_invalid:look_restore' using errcode = '22023';
  end if;
  select * into pack from atum.look_packs where id = p_pack for update;
  if not found or pack.publisher_kind <> 'app' then
    raise exception 'refused:look_pack_missing' using errcode = 'P0002';
  end if;
  subject := jsonb_build_object('pack_id', p_pack, 'expected_current', p_expected_current,
    'restore_version', p_restore_version);
  select * into prior from atum_private.app_registry_actions where operation_id = p_operation;
  if found then
    if prior.action = 'look_restore' and prior.subject = subject then
      return jsonb_build_object('pack_id', p_pack, 'current_version', pack.current_version, 'replayed', true);
    end if;
    raise exception 'refused:operation_conflict' using errcode = 'PT409';
  end if;
  if pack.current_version is distinct from p_expected_current then
    raise exception 'refused:look_pointer_moved' using errcode = 'PT409';
  end if;

  if p_restore_version is not null then
    if not exists (select 1 from atum.look_pack_versions v
                   where v.pack_id = p_pack and v.version = p_restore_version and v.state = 'published') then
      raise exception 'refused:look_version_not_published' using errcode = 'PT409';
    end if;
    if exists (
      select 1 from atum.look_pack_versions v
      cross join lateral unnest(v.blob_digests) d
      left join atum.look_assets a on a.sha256 = d
      where v.pack_id = p_pack and v.version = p_restore_version
        and (a.sha256 is null or a.stored_at is null)) then
      raise exception 'refused:look_assets_missing' using errcode = 'PT409';
    end if;
    update atum.look_packs set current_version = p_restore_version, updated_at = clock_timestamp()
     where id = p_pack;
  else
    select r.body into captured from atum_private.app_promotion_records r
    where r.app_id = pack.app_id and r.kind = 'look_pointer'
    order by r.created_at desc, r.id desc limit 1;
    if captured is null or captured -> 'current_version' is distinct from 'null'::jsonb
      or (captured ->> 'pack_id' is not null and captured ->> 'pack_id' <> p_pack::text) then
      raise exception 'refused:look_prior_pointer_not_null' using errcode = 'PT409';
    end if;
    if pack.current_version is not null then
      update atum.look_pack_versions set state = 'withdrawn', withdrawn_at = clock_timestamp()
       where pack_id = p_pack and version = pack.current_version and state = 'published';
      update atum.look_packs set current_version = null, updated_at = clock_timestamp() where id = p_pack;
    end if;
  end if;
  insert into atum_private.app_registry_actions(action, operation_id, app_id, subject, authenticated_actor, operator_label)
  values ('look_restore', p_operation, pack.app_id, subject, session_user, label);
  return jsonb_build_object('pack_id', p_pack, 'current_version', p_restore_version, 'replayed', false);
end $$;

-- ---------------------------------------------------------------------------
-- Private sources and catalog placeholders
-- ---------------------------------------------------------------------------

-- The registration's agent-source template (apps/shell/src/lib/app-registration.ts),
-- checked with the descriptor validator the host binding already has to pass.
create function atum.app_agent_sources_put(
  p_operator_label text, p_app uuid, p_app_version uuid, p_sources jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  label text := atum_private.app_registry_label(p_operator_label);
  stored atum_private.app_agent_sources;
begin
  if p_app is null or p_app_version is null or p_sources is null
    or jsonb_typeof(p_sources) <> 'array' or jsonb_array_length(p_sources) > 16
    or octet_length(p_sources::text) > 65536
    or exists (
      select 1 from jsonb_array_elements(p_sources) t
      where not coalesce(
        atum_private.json_keys_exact(t, array['id','kind','authority','optOutGate','revision',
          'readCapabilities','scan','provenanceTags','policyTags'], '{}'::text[])
        and t ->> 'authority' = 'matrix_owner_room' and t ->> 'optOutGate' = 'team_spaces'
        and jsonb_typeof(t -> 'scan') = 'object' and char_length(t ->> 'id') <= 64
        and atum_private.agent_source_descriptor_valid(
          (t - 'authority') || jsonb_build_object('connectionRef', 'template', 'scopeRef', 'template')), false))
    or (select count(distinct t ->> 'id') from jsonb_array_elements(p_sources) t) <> jsonb_array_length(p_sources) then
    raise exception 'app_registry_invalid:agent_sources' using errcode = '22023';
  end if;
  if not exists (select 1 from atum.app_versions v where v.id = p_app_version and v.app_id = p_app) then
    raise exception 'refused:version_missing' using errcode = 'P0002';
  end if;
  insert into atum_private.app_agent_sources(app_id, app_version_id, sources, authenticated_actor, operator_label)
  values (p_app, p_app_version, p_sources, session_user, label)
  on conflict (app_id) do update set app_version_id = excluded.app_version_id, sources = excluded.sources,
    authenticated_actor = excluded.authenticated_actor, operator_label = excluded.operator_label,
    updated_at = clock_timestamp()
  returning * into stored;
  return to_jsonb(stored);
end $$;

-- Presentation-only roster rows. Their identities must never be issuable: the version id
-- is no real version or app, and the app id is no active, pinned app.
create function atum.app_catalog_placeholders_put(p_operator_label text, p_placeholder jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  label text := atum_private.app_registry_label(p_operator_label);
  uuid_re constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
  target_app uuid;
  target_version uuid;
  target_slug text;
  stored atum_private.app_catalog_placeholders;
begin
  if p_placeholder is null
    or not atum_private.json_keys_exact(p_placeholder,
      array['app_id','slug','placeholder_version_id','name','avatar_src'], '{}'::text[])
    or not atum_private.app_registry_json_string(p_placeholder -> 'app_id', uuid_re)
    or not atum_private.app_registry_json_string(p_placeholder -> 'placeholder_version_id', uuid_re)
    or not atum_private.app_registry_json_string(p_placeholder -> 'slug', '^[a-z0-9][a-z0-9-]{1,62}$')
    or not atum_private.json_keys_exact(p_placeholder -> 'name', array['vi','en'], '{}'::text[])
    or exists (
      select 1 from jsonb_each(p_placeholder -> 'name') n
      where jsonb_typeof(n.value) <> 'string' or char_length(n.value #>> '{}') not between 1 and 1000
        or btrim(n.value #>> '{}') = '')
    or not (p_placeholder -> 'avatar_src' = 'null'::jsonb
      or atum_private.app_registry_json_string(p_placeholder -> 'avatar_src',
        '^/(specialists/[A-Za-z0-9._-]{1,120}|api/matrix/v1/look-assets/[a-f0-9]{64})$')) then
    raise exception 'app_registry_invalid:placeholder' using errcode = '22023';
  end if;
  target_app := (p_placeholder ->> 'app_id')::uuid;
  target_version := (p_placeholder ->> 'placeholder_version_id')::uuid;
  target_slug := p_placeholder ->> 'slug';
  perform pg_advisory_xact_lock(hashtextextended('atum.app-registry:reserve', 0));
  if target_app = target_version
    or exists (select from atum_private.app_catalog_placeholders p
               where p.app_id = target_version or p.placeholder_version_id = target_app)
    or exists (select 1 from atum.app_versions v where v.id in (target_app, target_version))
    or exists (select 1 from atum.apps a where a.id = target_version)
    or exists (select 1 from atum.apps a
               where a.id = target_app and a.status = 'active' and a.active_version_id is not null) then
    raise exception 'refused:placeholder_identity_issuable' using errcode = 'PT409';
  end if;
  -- A slug match with a different app id must not move metadata across app identities.
  if exists (select 1 from atum.apps a where (a.id = target_app) <> (a.slug = target_slug)
             and (a.id = target_app or a.slug = target_slug)) then
    raise exception 'refused:placeholder_conflict' using errcode = 'PT409';
  end if;
  begin
    insert into atum_private.app_catalog_placeholders(app_id, slug, placeholder_version_id, name, avatar_src,
      authenticated_actor, operator_label)
    values (target_app, target_slug, target_version, p_placeholder -> 'name',
      p_placeholder ->> 'avatar_src', session_user, label)
    on conflict (app_id) do update set slug = excluded.slug,
      placeholder_version_id = excluded.placeholder_version_id, name = excluded.name,
      avatar_src = excluded.avatar_src, authenticated_actor = excluded.authenticated_actor,
      operator_label = excluded.operator_label, updated_at = clock_timestamp()
    returning * into stored;
  exception when unique_violation then
    raise exception 'refused:placeholder_conflict' using errcode = 'PT409';
  end;
  return to_jsonb(stored);
end $$;

-- ---------------------------------------------------------------------------
-- Promotion records
-- ---------------------------------------------------------------------------

create function atum.app_promotion_record_append(
  p_operator_label text, p_app uuid, p_kind text, p_operation uuid, p_plan_sha256 text, p_body jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  label text := atum_private.app_registry_label(p_operator_label);
  stored atum_private.app_promotion_records;
  pinned uuid;
  approval atum_private.app_registration_approvals;
  original_version uuid;
  prior_state text;
begin
  if p_app is null or p_kind is null
    or p_kind not in ('plan','rehearsal','unsigned_rehearsal','receipt','stop','open','look_pointer')
    or p_body is null or jsonb_typeof(p_body) <> 'object' or octet_length(p_body::text) > 1048576
    or (p_plan_sha256 is not null and p_plan_sha256 !~ '^[0-9a-f]{64}$')
    or (p_plan_sha256 is null and p_kind not in ('stop','look_pointer'))
    or (p_operation is null and p_kind in ('receipt','stop','open')) then
    raise exception 'app_registry_invalid:promotion_record' using errcode = '22023';
  end if;
  -- The body names the plan it belongs to, and it is this one.
  if coalesce(p_body -> 'plan_sha256', 'null'::jsonb) is distinct from coalesce(to_jsonb(p_plan_sha256), 'null'::jsonb) then
    raise exception 'refused:promotion_record_plan_mismatch' using errcode = '22023';
  end if;
  -- Redacted by construction: no key anywhere in the body may be named like a credential.
  if exists (
    select 1 from jsonb_path_query(p_body, '$.** ? (@.type() == "object").keyvalue().key') k
    where (k #>> '{}') ~* '(secret|token|bearer|password|private[_-]?key)') then
    raise exception 'refused:promotion_record_secret_key' using errcode = '22023';
  end if;
  -- The one body shape another function reads: look_pack_restore.
  if p_kind = 'look_pointer' and not coalesce(
    atum_private.json_keys_exact(p_body, array['pack_id','current_version','version_digest','icon_sha256'],
      array['plan_sha256'])
    and (p_body -> 'pack_id' = 'null'::jsonb or atum_private.app_registry_json_string(p_body -> 'pack_id',
      '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'))
    and (p_body -> 'current_version' = 'null'::jsonb
      or atum_private.json_int(p_body -> 'current_version', 1, 2147483647) is not null)
    and (p_body -> 'version_digest' = 'null'::jsonb
      or atum_private.app_registry_json_string(p_body -> 'version_digest', '^[a-f0-9]{64}$'))
    and ((p_body -> 'current_version' = 'null'::jsonb) = (p_body -> 'version_digest' = 'null'::jsonb))
    and (p_body -> 'icon_sha256' = 'null'::jsonb
      or atum_private.app_registry_json_string(p_body -> 'icon_sha256', '^[a-f0-9]{64}$')), false) then
    raise exception 'app_registry_invalid:look_pointer' using errcode = '22023';
  end if;
  select case when status = 'active' then active_version_id end into pinned from atum.apps where id = p_app for update;
  if not found then
    raise exception 'refused:app_missing' using errcode = 'P0002';
  end if;
  if p_operation is not null then
    perform pg_advisory_xact_lock(hashtextextended('atum.app-registry:operation:' || p_operation, 0));
    -- No new step after a committed result; one operation cannot describe two
    -- different apps or plans, even across record kinds.
    if exists (select from atum_private.app_promotion_records r where r.operation_id = p_operation
          and (r.kind in ('receipt','stop','open') or r.app_id <> p_app
            or (r.plan_sha256 is not null and p_plan_sha256 is not null and r.plan_sha256 <> p_plan_sha256)
            or (p_kind = 'plan' and r.kind in ('rehearsal','unsigned_rehearsal'))))
      or exists (select from atum_private.app_registration_approval_withdrawals w
                 join atum_private.app_registration_approvals ap using (approval_id)
                 where w.operation_id = p_operation and (ap.app_id <> p_app or p_kind <> 'stop')) then
      raise exception 'refused:operation_conflict' using errcode = 'PT409';
    end if;
    select * into approval from atum_private.app_registration_approvals where operation_id = p_operation;
    if found and (approval.app_id <> p_app or p_kind in ('plan','stop','open')
        or (approval.statement::jsonb ->> 'origin' = 'operator'
            and approval.statement::jsonb ->> 'review_digest' is distinct from p_plan_sha256)) then
      raise exception 'refused:operation_conflict' using errcode = 'PT409';
    end if;
  end if;
  -- A receipt is the tool's durable success signal. An unsigned plan or a
  -- rehearsal is not a receipt. First application must bind before recording
  -- success; reactivation uses an existing generation under a fresh operation.
  if p_kind = 'receipt' or (p_kind = 'stop' and p_body ->> 'to_state' = 'rolled_back') then
    if not coalesce((p_body ->> 'from_state', p_body ->> 'to_state') in
        (('absent','live'), ('live','rolled_back'), ('rolled_back','live')), false) then
      raise exception 'app_registry_invalid:receipt_transition' using errcode = '22023';
    end if;
    -- Follow the immutable plan, not the latest approval across the whole app.
    -- A later resign may have replaced the generation but never its version.
    select r.body ->> 'to_state' into prior_state from atum_private.app_promotion_records r
    where r.app_id = p_app and r.plan_sha256 = p_plan_sha256
      and (r.kind = 'receipt' or (r.kind = 'stop' and r.body ->> 'to_state' = 'rolled_back'))
    order by r.created_at desc, r.id desc limit 1;
    if coalesce(prior_state, 'absent') <> p_body ->> 'from_state' then
      raise exception 'refused:receipt_out_of_order' using errcode = 'PT409';
    end if;
    if (p_body ->> 'from_state' = 'absent') <> (approval.approval_id is not null)
      or (approval.approval_id is not null and approval.app_version_id is distinct from pinned) then
      raise exception 'refused:receipt_approval_mismatch' using errcode = 'PT409';
    end if;
    if prior_state is not null then
      select ap.app_version_id into original_version from atum_private.app_promotion_records r
      join atum_private.app_registration_approvals ap using (app_id, operation_id)
      where r.app_id = p_app and r.kind = 'receipt' and r.plan_sha256 = p_plan_sha256
        and r.body ->> 'from_state' = 'absent';
      if original_version is null or (pinned is not distinct from original_version) <> (p_body ->> 'to_state' = 'live') then
        raise exception 'refused:receipt_approval_mismatch' using errcode = 'PT409';
      end if;
    end if;
    if p_body ->> 'to_state' = 'live' then
      if approval.approval_id is null then
        select * into approval from atum_private.app_registration_approvals
        where app_id = p_app and app_version_id = pinned order by generation desc limit 1;
      end if;
      if approval.approval_id is null then
        raise exception 'refused:receipt_approval_mismatch' using errcode = 'PT409';
      end if;
      perform atum.app_registry_approval_require_current(p_operation, pinned, approval.statement_sha256);
    end if;
  end if;
  begin
    insert into atum_private.app_promotion_records(app_id, kind, operation_id, plan_sha256, body,
      authenticated_actor, operator_label)
    values (p_app, p_kind, p_operation, p_plan_sha256, p_body, session_user, label)
    returning * into stored;
  exception when unique_violation then
    -- One receipt, stop or open per operation id.
    raise exception 'refused:operation_conflict' using errcode = 'PT409';
  end;
  return to_jsonb(stored);
end $$;

create function atum.app_promotion_record_read(p_app uuid) returns jsonb
language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(to_jsonb(r) order by r.created_at, r.id), '[]'::jsonb)
  from atum_private.app_promotion_records r where r.app_id = p_app
$$;

-- The committed receipt, stop or open of one operation, or null.
create function atum.app_promotion_record_by_operation(p_operation uuid) returns jsonb
language sql stable security definer set search_path = '' as $$
  select to_jsonb(r) from atum_private.app_promotion_records r
  where r.operation_id = p_operation and r.kind in ('receipt','stop','open')
$$;

-- ---------------------------------------------------------------------------
-- Privileges: revoke everything, then grant exact signatures (the 0318 form)
-- ---------------------------------------------------------------------------

revoke all on function
  atum_private.app_registry_insert_only(),
  atum_private.app_promotion_unsigned_cannot_commit(),
  atum_private.app_registry_label(text),
  atum_private.app_registry_sha256(text),
  atum_private.app_registry_json_string(jsonb, text),
  atum_private.app_registry_declarations(uuid, uuid),
  atum_private.app_registry_current_approval(uuid, uuid),
  atum_private.app_registry_projection(atum.apps),
  atum_private.app_registry_statement(text),
  atum_private.app_registry_require_not_revoked(uuid),
  atum.app_registry_resolve(text),
  atum.app_registry_active(),
  atum.look_assets_exist(text[]),
  atum.app_agent_sources_read(),
  atum.app_catalog_placeholders_read(),
  atum.app_registry_reserve(text, uuid, text, text),
  atum.app_registry_document_put(text, uuid, text, text),
  atum.app_registry_document_get(text),
  atum.app_registry_draft_put(text, uuid, jsonb),
  atum.app_registry_version_read(uuid),
  atum.app_attestation_evidence_put(text, uuid, text, text),
  atum.app_attestation_evidence_get(text),
  atum.app_registry_approval_bind(text, uuid, text, text),
  atum.app_registry_approval_require_current(uuid, uuid, text),
  atum.app_registry_approval_withdraw(text, uuid, uuid, text),
  atum.app_icon_approve(text, uuid, uuid, jsonb),
  atum.look_pack_restore(text, uuid, uuid, integer, integer),
  atum.app_agent_sources_put(text, uuid, uuid, jsonb),
  atum.app_catalog_placeholders_put(text, jsonb),
  atum.app_promotion_record_append(text, uuid, text, uuid, text, jsonb),
  atum.app_promotion_record_read(uuid),
  atum.app_promotion_record_by_operation(uuid)
  from public, anon, authenticated, service_role, atum_app_registry_authority;

grant execute on function
  atum.app_registry_resolve(text),
  atum.app_registry_active(),
  atum.look_assets_exist(text[]),
  atum.app_agent_sources_read(),
  atum.app_catalog_placeholders_read()
  to service_role;

grant execute on function
  atum.app_registry_reserve(text, uuid, text, text),
  atum.app_registry_document_put(text, uuid, text, text),
  atum.app_registry_document_get(text),
  atum.app_registry_draft_put(text, uuid, jsonb),
  atum.app_registry_version_read(uuid),
  atum.app_attestation_evidence_put(text, uuid, text, text),
  atum.app_attestation_evidence_get(text),
  atum.app_registry_approval_withdraw(text, uuid, uuid, text),
  atum.app_icon_approve(text, uuid, uuid, jsonb),
  atum.look_pack_restore(text, uuid, uuid, integer, integer),
  atum.app_agent_sources_put(text, uuid, uuid, jsonb),
  atum.app_catalog_placeholders_put(text, jsonb),
  atum.app_promotion_record_append(text, uuid, text, uuid, text, jsonb),
  atum.app_promotion_record_read(uuid),
  atum.app_promotion_record_by_operation(uuid)
  to atum_app_registry_authority;

-- atum.app_registry_approval_bind and atum.app_registry_approval_require_current are
-- deliberately granted to no role: only their owner, the promotion executor, runs them.

comment on table atum_private.app_registration_documents is
  '0651: content-addressed public app registration projections; insert-only';
comment on table atum_private.app_registration_approvals is
  '0651: one row per signed approval generation, columns copied from the statement; insert-only';
comment on table atum_private.app_registration_approval_withdrawals is
  '0651: at most one withdrawal per approval; insert-only, so withdrawal is monotone';
comment on table atum_private.app_attestation_evidence is
  '0651: content-addressed attestation evidence records; insert-only';
comment on table atum_private.app_agent_sources is
  '0651: operator-reviewed private agent-source templates per app and version';
comment on table atum_private.app_catalog_placeholders is
  '0651: presentation-only roster rows with non-issuable identities';
comment on table atum_private.app_promotion_records is
  '0651: append-only promotion plans, rehearsals, receipts, stops, opens and look pointers';
comment on table atum_private.app_registry_actions is
  '0651: audit identity and operation idempotency for registry writes to pre-registry tables; insert-only';

commit;
