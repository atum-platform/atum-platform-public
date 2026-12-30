-- B19 S2: the platform authority for atum.company-workspace/1.1 (humans-only Team Space).
--
-- Spec: spec/company-workspace/v1.1 (frozen pack). This migration adds new entry points and
-- never widens `atum.company_workspace_command`: the v1 function's result stays byte-identical
-- (the pgTAP golden test checks its exact key sets). The v1 wrapper only seeds the default
-- channel after a successful create, which the v1 result does not project.
--
-- New entry points (all security definer, search_path=pg_catalog,pg_temp, service_role only):
--   atum.company_workspace_command_v11  list/read/create/invite/accept/remove-member/leave/
--                                       create-project/project-member on the 1.1 wire
--   atum.company_member_revoke          the one revocation core: leave, remove-member and the
--                                       account-deletion service entry
--
-- New state: member refs (32 random stored bytes, one per company+person, created at first
-- invitation and reused on readmission), the admin failure budget, the pilot creation
-- allow-list (empty here; the owner is seeded only at activation), revocation request replay,
-- the default channel marker, and company retirement.
--
-- Rollback: supabase/rollbacks/0248_company_workspace_v1_1_platform.down.sql.
begin;

do $$ begin
  if to_regclass('atum_private.company_workspaces') is null
    or to_regclass('atum_private.company_channels') is null
    or to_regclass('atum_private.company_member_removal_channels') is null
    or to_regprocedure('atum.company_workspace_command(uuid,text,uuid,jsonb)') is null then
    raise exception '0248 refused: apply 0197 (and its company/channel predecessors) first';
  end if;
end $$;

-- ── State ─────────────────────────────────────────────────────────────────────────────
alter table atum_private.company_workspaces add column retired_at timestamptz;
alter table atum_private.company_channels add column system_key text
  check (system_key is null or system_key in ('default'));
create unique index company_channels_one_default on atum_private.company_channels(company)
  where system_key = 'default';

create table atum_private.company_member_refs (
  company uuid not null references atum_private.company_workspaces(principal),
  member uuid not null references atum.principals(id),
  member_ref text not null unique check (member_ref ~ '^[A-Za-z0-9_-]{43}$'),
  created_at timestamptz not null default clock_timestamp(),
  primary key (company, member)
);
alter table atum_private.company_member_refs enable row level security;
revoke all on atum_private.company_member_refs from public,anon,authenticated,service_role;

create table atum_private.company_invite_failures (
  id bigint generated always as identity primary key,
  actor uuid not null references atum.principals(id),
  created_at timestamptz not null default clock_timestamp()
);
create index company_invite_failures_actor_window_idx
  on atum_private.company_invite_failures(actor, created_at desc);
alter table atum_private.company_invite_failures enable row level security;
revoke all on atum_private.company_invite_failures from public,anon,authenticated,service_role;

-- Who may create a company. Empty in this migration: the owner row is seeded only at
-- activation (documented in the session log), never by the migration.
create table atum_private.company_creation_allowlist (
  principal uuid primary key references atum.principals(id),
  note text not null default '' check (length(note) <= 200),
  created_at timestamptz not null default clock_timestamp()
);
alter table atum_private.company_creation_allowlist enable row level security;
revoke all on atum_private.company_creation_allowlist from public,anon,authenticated,service_role;

create table atum_private.company_invite_bindings (
  actor uuid not null references atum.principals(id),
  request uuid not null,
  company uuid not null references atum_private.company_workspaces(principal),
  normalized_handle text not null check (normalized_handle ~ '^[a-z][a-z0-9_]{2,31}$'),
  role text not null check (role in ('admin','member')),
  target uuid not null references atum.principals(id),
  created_at timestamptz not null default clock_timestamp(),
  primary key (actor, request)
);
alter table atum_private.company_invite_bindings enable row level security;
revoke all on atum_private.company_invite_bindings from public,anon,authenticated,service_role;

create table atum_private.company_revocations (
  actor uuid not null references atum.principals(id),
  request uuid not null,
  entry text not null check (entry in ('leave','remove-member','account-deletion')),
  company uuid not null references atum_private.company_workspaces(principal),
  member uuid not null references atum.principals(id),
  retired boolean not null default false,
  created_at timestamptz not null default clock_timestamp(),
  primary key (actor, request)
);
alter table atum_private.company_revocations enable row level security;
revoke all on atum_private.company_revocations from public,anon,authenticated,service_role;

-- ── Helpers ───────────────────────────────────────────────────────────────────────────
-- Stable, unlinkable ref: 32 random bytes as base64url, stored once per (company, person)
-- and reused after removal/readmission. No key exists to manage or rotate.
create function atum_private.company_member_ref(p_company uuid, p_member uuid) returns text
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_ref text;
begin
  if p_company is null or p_member is null then raise exception 'matrix_invalid'; end if;
  insert into atum_private.company_member_refs(company,member,member_ref)
    values (p_company,p_member,
      translate(rtrim(encode(extensions.gen_random_bytes(32),'base64'),'='),'+/','-_'))
    on conflict (company,member) do nothing;
  select member_ref into v_ref from atum_private.company_member_refs
    where company=p_company and member=p_member;
  return v_ref;
end $$;

-- Legacy memberships (there are none in production) get their ref once, here; new rows get
-- theirs at create/invite. The value never changes for the life of the (company, person).
insert into atum_private.company_member_refs(company,member,member_ref)
  select m.company,m.member,
    translate(rtrim(encode(extensions.gen_random_bytes(32),'base64'),'='),'+/','-_')
  from atum_private.company_memberships m
  on conflict (company,member) do nothing;

create function atum_private.company_member_handle(p_member uuid) returns text
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select a.handle from atum_private.aliases a where a.principal=p_member and a.state='assigned'
$$;

create function atum_private.company_open(p_company uuid) returns boolean
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select coalesce((select w.retired_at is null and p.state='active'
    from atum_private.company_workspaces w join atum.principals p on p.id=w.principal
    where w.principal=p_company), false)
$$;

create function atum_private.company_role_v11(p_actor uuid,p_company uuid) returns text
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_role text;
begin
  perform atum_private.company_actor(p_actor);
  if not atum_private.company_open(p_company) then raise exception 'matrix_denied'; end if;
  select m.role into v_role from atum_private.company_memberships m
    where m.company=p_company and m.member=p_actor and m.state='active';
  if not found then raise exception 'matrix_denied'; end if;
  return v_role;
end $$;

create function atum_private.company_admitted(p_actor uuid) returns boolean
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select exists (select 1 from atum_private.company_creation_allowlist a where a.principal=p_actor)
$$;

-- ── Invitation helpers ────────────────────────────────────────────────────────────────
create function atum_private.company_invite_budget(p_actor uuid) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_ten integer; v_day integer; v_wait_ten integer; v_wait_day integer; v_wait integer;
begin
  perform pg_advisory_xact_lock(hashtextextended('company-invite-budget:'||p_actor::text,248));
  select count(*) into v_ten from atum_private.company_invite_failures
    where actor=p_actor and created_at > clock_timestamp()-interval '10 minutes';
  select count(*) into v_day from atum_private.company_invite_failures
    where actor=p_actor and created_at > clock_timestamp()-interval '24 hours';
  if v_ten < 10 and v_day < 50 then return; end if;
  if v_ten >= 10 then
    select ceil(extract(epoch from (min(created_at)+interval '10 minutes'-clock_timestamp())))::integer
      into v_wait_ten from atum_private.company_invite_failures
      where actor=p_actor and created_at > clock_timestamp()-interval '10 minutes';
  end if;
  if v_day >= 50 then
    select ceil(extract(epoch from (min(created_at)+interval '24 hours'-clock_timestamp())))::integer
      into v_wait_day from atum_private.company_invite_failures
      where actor=p_actor and created_at > clock_timestamp()-interval '24 hours';
  end if;
  v_wait:=greatest(coalesce(v_wait_ten,0),coalesce(v_wait_day,0),1);
  raise exception 'invite_lookup_limited' using errcode='PT429',detail=v_wait::text;
end $$;

-- The failure row must outlive the refusal, so the function returns a closed sentinel the
-- Shell maps to 404 instead of raising: a raised exception would roll the counter back with
-- the rest of the call's (sub)transaction. Nothing else ever returns this shape.
create function atum_private.company_invite_failed(p_actor uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  insert into atum_private.company_invite_failures(actor) values(p_actor);
  delete from atum_private.company_invite_failures
    where actor=p_actor and created_at <= clock_timestamp()-interval '24 hours';
  return jsonb_build_object('schemaVersion',2,'error','invite_target_unavailable');
end $$;

create function atum_private.company_summary_v11(p_company uuid,p_role text) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('id',c.principal,'displayName',c.display_name,
    'role',p_role,'authorityGeneration',c.generation)
  from atum_private.company_workspaces c where c.principal=p_company
$$;

create function atum_private.company_snapshot_v11(p_actor uuid,p_company uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_role text; v_default uuid; v_members jsonb; v_projects jsonb;
begin
  v_role:=atum_private.company_role_v11(p_actor,p_company);
  -- Refs are created at invitation/create and backfilled by this migration; the ensure is
  -- idempotent and only writes if a legacy row somehow lacks one.
  perform atum_private.company_member_ref(m.company,m.member)
    from atum_private.company_memberships m
    where m.company=p_company
      and not exists(select 1 from atum_private.company_member_refs r
        where r.company=m.company and r.member=m.member);
  select coalesce(jsonb_agg(jsonb_build_object(
      'memberRef',x.member_ref,'role',x.role,'state',x.state,
      'self',x.member=p_actor,
      'handle',case when x.state='removed' then null else x.handle end,
      'displayName',null) order by x.ord),'[]'::jsonb)
    into v_members
    from (
      select m.member,m.role,m.state,m.created_at,r.member_ref,
        atum_private.company_member_handle(m.member) handle,
        row_number() over (order by (m.state='removed') asc,
          case when m.state='removed' then m.created_at end desc nulls last, m.member) ord
      from atum_private.company_memberships m
      join atum_private.company_member_refs r
        on r.company=m.company and r.member=m.member
      where m.company=p_company and (v_role='admin' or m.state='active')
      order by (m.state='removed') asc,
        case when m.state='removed' then m.created_at end desc nulls last, m.member
      limit 100
    ) x;
  select coalesce(jsonb_agg(jsonb_build_object(
      'id',p.id,'displayName',p.display_name,'collaboration','not_provisioned',
      'memberRefs',coalesce((select jsonb_agg(r.member_ref order by pm.member)
        from atum_private.company_project_members pm
        join atum_private.company_memberships m
          on m.company=pm.company and m.member=pm.member
        join atum.principals h on h.id=m.member
        join atum_private.company_member_refs r
          on r.company=pm.company and r.member=pm.member
        where pm.company=p_company and pm.project=p.id
          and m.state='active' and h.state='active'),'[]'::jsonb)) order by p.id),'[]'::jsonb)
    into v_projects
    from atum_private.company_projects p
    where p.company=p_company and exists(select 1 from atum_private.company_project_members pm
      where pm.company=p_company and pm.project=p.id and pm.member=p_actor);
  select c.id into v_default from atum_private.company_channels c
    where c.company=p_company and c.system_key='default';
  return jsonb_build_object('schemaVersion',2,
    'company',atum_private.company_summary_v11(p_company,v_role),
    'members',v_members,'projects',v_projects,'defaultChannelId',v_default);
end $$;

create function atum_private.company_list_v11(p_actor uuid) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('schemaVersion',2,
    'companies',coalesce((select jsonb_agg(atum_private.company_summary_v11(m.company,m.role) order by m.company)
      from atum_private.company_memberships m
      join atum.principals p on p.id=m.company
      join atum_private.company_workspaces w on w.principal=m.company
      where m.member=p_actor and m.state='active' and p.state='active' and w.retired_at is null),'[]'::jsonb),
    'invitations',coalesce((select jsonb_agg(jsonb_build_object(
        'id',m.invitation,'companyId',m.company,'displayName',c.display_name,'role',m.role,
        'inviter',jsonb_build_object(
          'handle',case when inv.member is null then null else atum_private.company_member_handle(inv.member) end,
          'displayName',null)) order by m.company)
      from atum_private.company_memberships m
      join atum_private.company_workspaces c on c.principal=m.company and c.retired_at is null
      join atum.principals p on p.id=m.company and p.state='active'
      left join atum_private.company_memberships inv
        on inv.company=m.company and inv.member=m.invited_by and inv.state='active'
      where m.member=p_actor and m.state='invited'),'[]'::jsonb),
    'canCreate',atum_private.company_admitted(p_actor))
$$;

create function atum_private.company_resolve_handle(p_company uuid,p_handle text) returns uuid
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare v_handle text:=atum_private.alias_normalize(p_handle); v_issuer text; v_target uuid;
begin
  if v_handle is null then return null; end if;
  select issuer into v_issuer from atum_private.company_workspaces where principal=p_company;
  if v_issuer is null then return null; end if;
  select a.principal into v_target
    from atum_private.aliases a
    join atum.principals p on p.id=a.principal
    join atum.principal_identities i on i.principal=p.id
    where a.handle=v_handle and a.state='assigned'
      and p.kind='human' and p.state='active' and i.issuer=v_issuer;
  return v_target;
end $$;

-- ── The 1.1 command ───────────────────────────────────────────────────────────────────
create function atum.company_workspace_command_v11(
  p_actor uuid,p_operation text,p_company uuid,p_input jsonb
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  v_issuer text; v_keys text[]; v_request uuid; v_prior atum_private.company_requests;
  v_binding atum_private.company_invite_bindings; v_company uuid:=p_company;
  v_role text; v_name text; v_member uuid; v_target uuid; v_normalized text;
  v_generation bigint; v_project uuid; v_included boolean; v_affected integer:=0; v_result jsonb;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or octet_length(p_input::text)>4096
    or p_operation is null then raise exception 'matrix_invalid'; end if;
  v_issuer:=atum_private.company_actor(p_actor);
  if p_operation='list' then
    if p_company is not null or p_input<>'{}'::jsonb then raise exception 'matrix_invalid'; end if;
    return atum_private.company_list_v11(p_actor);
  end if;
  if p_operation='read' then
    if p_company is null or p_input<>'{}'::jsonb then raise exception 'matrix_invalid'; end if;
    return atum_private.company_snapshot_v11(p_actor,p_company);
  end if;
  v_keys:=case p_operation
    when 'create' then array['requestId','displayName']
    when 'invite' then array['requestId','memberHandle','role']
    when 'accept' then array['requestId','invitationId']
    when 'remove-member' then array['requestId','memberRef']
    when 'leave' then array['requestId']
    when 'create-project' then array['requestId','displayName']
    when 'project-member' then array['requestId','projectId','memberRef','included'] end;
  if v_keys is null or (select count(*) from jsonb_object_keys(p_input))<>cardinality(v_keys)
    or not p_input ?& v_keys or jsonb_typeof(p_input->'requestId')<>'string'
    or (p_input->>'requestId') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or (p_operation='create')<>(p_company is null) then raise exception 'matrix_invalid'; end if;
  v_request:=(p_input->>'requestId')::uuid;

  if p_operation='leave' then
    v_result:=atum.company_member_revoke('leave',p_actor,p_company,p_actor,v_request,p_input);
    if v_result->>'outcome'='blocked' then raise exception 'last_admin' using errcode='PT409'; end if;
    return jsonb_build_object('schemaVersion',2,'companyId',p_company,
      'state',v_result->>'outcome','retired',(v_result->>'retired')::boolean,
      'authorityGeneration',(v_result->>'authorityGeneration')::bigint);
  end if;

  if p_operation='invite' then
    if jsonb_typeof(p_input->'memberHandle')<>'string'
      or octet_length(p_input->>'memberHandle')>33
      or jsonb_typeof(p_input->'role')<>'string'
      or p_input->>'role' not in ('admin','member') then raise exception 'matrix_invalid'; end if;
    perform pg_advisory_xact_lock(hashtextextended('company-actor:'||p_actor::text,164));
    -- 1. The caller is an active admin of this company. No alias read has happened yet.
    v_role:=atum_private.company_role_v11(p_actor,p_company);
    if v_role<>'admin' then raise exception 'matrix_denied'; end if;
    -- 2. Replay is answered from the person resolved first, never re-resolved.
    select * into v_prior from atum_private.company_requests where actor=p_actor and request=v_request;
    if found then
      if (v_prior.operation,v_prior.requested_company) is distinct from ('invite',p_company) then
        raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
      select * into v_binding from atum_private.company_invite_bindings
        where actor=p_actor and request=v_request;
      if not found or v_binding.company<>p_company
        or v_binding.normalized_handle is distinct from atum_private.alias_normalize(p_input->>'memberHandle')
        or v_binding.role is distinct from p_input->>'role' then
        raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
      return atum_private.company_snapshot_v11(p_actor,v_binding.company);
    end if;
    -- 3. The admin's failed-resolution budget, before any handle work.
    perform atum_private.company_invite_budget(p_actor);
    -- 4. Grammar: the client's own text, never counted.
    v_normalized:=atum_private.alias_normalize(p_input->>'memberHandle');
    if v_normalized is null then raise exception 'matrix_invalid'; end if;
    -- 5-6. Resolve and check eligibility. Every refusal after grammar is the same 404 and counts.
    v_target:=atum_private.company_resolve_handle(p_company,p_input->>'memberHandle');
    if v_target is null then return atum_private.company_invite_failed(p_actor); end if;
    if exists(select 1 from atum_private.company_memberships
      where company=p_company and member=v_target and state in ('invited','active','revoking'))
      then return atum_private.company_invite_failed(p_actor); end if;
    if (select count(*) from atum_private.company_memberships
        where company=p_company and state<>'removed')>=100
      or (select count(*) from atum_private.company_memberships
        where member=v_target and state<>'removed')>=100
      then return atum_private.company_invite_failed(p_actor); end if;
    -- 7. Bind and insert, or readmit the same membership row.
    perform 1 from atum_private.company_workspaces
      where principal=p_company and retired_at is null for update;
    if not found then raise exception 'matrix_denied'; end if;
    perform atum_private.company_member_ref(p_company,v_target);
    if exists(select 1 from atum_private.company_memberships
      where company=p_company and member=v_target and state='removed') then
      update atum_private.company_memberships
        set state='invited',role=p_input->>'role',invitation=gen_random_uuid(),
          invited_by=p_actor,accepted_at=null
        where company=p_company and member=v_target and state='removed';
      delete from atum_private.company_member_removal_channels
        where company=p_company and member=v_target;
    else
      insert into atum_private.company_memberships(company,member,role,state,invited_by)
        values(p_company,v_target,p_input->>'role','invited',p_actor);
    end if;
    update atum_private.company_workspaces set generation=generation+1
      where principal=p_company returning generation into v_generation;
    insert into atum_private.company_requests(actor,request,operation,requested_company,input,result_company)
      values(p_actor,v_request,'invite',p_company,p_input,p_company);
    insert into atum_private.company_invite_bindings(actor,request,company,normalized_handle,role,target)
      values(p_actor,v_request,p_company,v_normalized,p_input->>'role',v_target);
    return atum_private.company_snapshot_v11(p_actor,p_company);
  end if;

  if p_operation='create' then
    if jsonb_typeof(p_input->'displayName')<>'string' then raise exception 'matrix_invalid'; end if;
    v_name:=btrim(p_input->>'displayName');
    if length(v_name) not between 1 and 120 or v_name ~ '[[:cntrl:]]' then raise exception 'matrix_invalid'; end if;
    perform pg_advisory_xact_lock(hashtextextended('company-membership-cap',164));
    perform pg_advisory_xact_lock(hashtextextended('company-actor:'||p_actor::text,164));
    select * into v_prior from atum_private.company_requests where actor=p_actor and request=v_request;
    if found then
      if (v_prior.operation,v_prior.requested_company,v_prior.input) is distinct from ('create',null,p_input)
        then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
      return atum_private.company_snapshot_v11(p_actor,v_prior.result_company);
    end if;
    -- Pilot admission decides creation, after replay so a replay is never re-evaluated.
    if not atum_private.company_admitted(p_actor)
      then raise exception 'company_creation_closed' using errcode='42501'; end if;
    if (select count(*) from atum_private.company_workspaces where created_by=p_actor)>=10
      then raise exception 'matrix_company_limit' using errcode='PT429',detail='86400'; end if;
    if (select count(*) from atum_private.company_memberships where member=p_actor)>=100
      then raise exception 'matrix_company_limit' using errcode='PT429',detail='86400'; end if;
    insert into atum.principals(kind) values('organization') returning id into v_company;
    insert into atum_private.company_workspaces(principal,issuer,display_name,created_by)
      values(v_company,v_issuer,v_name,p_actor);
    insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at)
      values(v_company,p_actor,'admin','active',p_actor,clock_timestamp());
    perform atum_private.company_member_ref(v_company,p_actor);
    insert into atum_private.company_channels(company,display_name,visibility,state,project,created_by,system_key)
      values(v_company,'general','company','provisioning',null,p_actor,'default');
    insert into atum_private.company_requests(actor,request,operation,requested_company,input,result_company)
      values(p_actor,v_request,'create',null,p_input,v_company);
    return atum_private.company_snapshot_v11(p_actor,v_company);
  end if;

  if p_operation='accept' then
    if jsonb_typeof(p_input->'invitationId')<>'string'
      or (p_input->>'invitationId') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
      then raise exception 'matrix_invalid'; end if;
    perform pg_advisory_xact_lock(hashtextextended('company-actor:'||p_actor::text,164));
    select * into v_prior from atum_private.company_requests where actor=p_actor and request=v_request;
    if found then
      if (v_prior.operation,v_prior.requested_company,v_prior.input) is distinct from ('accept',p_company,p_input)
        then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
      return atum_private.company_snapshot_v11(p_actor,p_company);
    end if;
    perform 1 from atum_private.company_workspaces where principal=p_company for update;
    if not found or not atum_private.company_open(p_company) then raise exception 'matrix_denied'; end if;
    update atum_private.company_memberships set state='active',accepted_at=clock_timestamp()
      where company=p_company and member=p_actor
        and invitation=(p_input->>'invitationId')::uuid and state='invited';
    if not found then raise exception 'matrix_denied'; end if;
    perform atum_private.company_member_ref(p_company,p_actor);
    update atum_private.company_workspaces set generation=generation+1
      where principal=p_company returning generation into v_generation;
    insert into atum_private.company_requests(actor,request,operation,requested_company,input,result_company)
      values(p_actor,v_request,'accept',p_company,p_input,p_company);
    return atum_private.company_snapshot_v11(p_actor,p_company);
  end if;

  if p_operation in ('create-project','project-member') then
    if p_operation='create-project' then
      if jsonb_typeof(p_input->'displayName')<>'string' then raise exception 'matrix_invalid'; end if;
      v_name:=btrim(p_input->>'displayName');
      if length(v_name) not between 1 and 120 or v_name ~ '[[:cntrl:]]' then raise exception 'matrix_invalid'; end if;
    else
      if jsonb_typeof(p_input->'projectId')<>'string'
        or (p_input->>'projectId') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
        or jsonb_typeof(p_input->'memberRef')<>'string'
        or (p_input->>'memberRef') !~ '^[A-Za-z0-9_-]{43}$'
        or jsonb_typeof(p_input->'included')<>'boolean' then raise exception 'matrix_invalid'; end if;
      v_project:=(p_input->>'projectId')::uuid;
      v_included:=(p_input->>'included')::boolean;
      select member into v_member from atum_private.company_member_refs
        where company=p_company and member_ref=p_input->>'memberRef';
      if v_member is null then raise exception 'matrix_not_found'; end if;
    end if;
    perform pg_advisory_xact_lock(hashtextextended('company-actor:'||p_actor::text,164));
    select * into v_prior from atum_private.company_requests where actor=p_actor and request=v_request;
    if found then
      if (v_prior.operation,v_prior.requested_company,v_prior.input) is distinct from (p_operation,p_company,p_input)
        then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
      return atum_private.company_snapshot_v11(p_actor,p_company);
    end if;
    perform 1 from atum_private.company_workspaces
      where principal=p_company and retired_at is null for update;
    if not found then raise exception 'matrix_denied'; end if;
    v_role:=atum_private.company_role_v11(p_actor,p_company);
    if v_role<>'admin' then raise exception 'matrix_denied'; end if;
    if p_operation='create-project' then
      if (select count(*) from atum_private.company_projects where company=p_company)>=100
        then raise exception 'matrix_company_limit' using errcode='PT429',detail='86400'; end if;
      insert into atum_private.company_projects(company,display_name,created_by)
        values(p_company,v_name,p_actor) returning id into v_project;
      insert into atum_private.company_project_members values(p_company,v_project,p_actor);
    else
      perform 1 from atum_private.company_projects where company=p_company and id=v_project;
      if not found then raise exception 'matrix_not_found'; end if;
      if v_included then
        perform 1 from atum_private.company_memberships m join atum.principals h on h.id=m.member
          where m.company=p_company and m.member=v_member and m.state='active' and h.state='active';
        if not found then raise exception 'matrix_denied'; end if;
        insert into atum_private.company_project_members values(p_company,v_project,v_member)
          on conflict do nothing;
      else
        delete from atum_private.company_project_members
          where company=p_company and project=v_project and member=v_member;
      end if;
      get diagnostics v_affected=row_count;
    end if;
    if p_operation<>'project-member' or v_affected>0 then
      update atum_private.company_workspaces set generation=generation+1
        where principal=p_company returning generation into v_generation;
    end if;
    insert into atum_private.company_requests(actor,request,operation,requested_company,input,result_company)
      values(p_actor,v_request,p_operation,p_company,p_input,p_company);
    return atum_private.company_snapshot_v11(p_actor,p_company);
  end if;

  if p_operation='remove-member' then
    if jsonb_typeof(p_input->'memberRef')<>'string'
      or (p_input->>'memberRef') !~ '^[A-Za-z0-9_-]{43}$' then raise exception 'matrix_invalid'; end if;
    select member into v_member from atum_private.company_member_refs
      where company=p_company and member_ref=p_input->>'memberRef';
    if v_member is null then raise exception 'matrix_not_found'; end if;
    if v_member=p_actor then raise exception 'matrix_invalid'; end if;
    v_result:=atum.company_member_revoke('remove-member',p_actor,p_company,v_member,v_request,p_input);
    if v_result->>'outcome'='blocked' then raise exception 'last_admin' using errcode='PT409'; end if;
    return jsonb_build_object('schemaVersion',2,'companyId',p_company,
      'memberRef',p_input->>'memberRef','state',v_result->>'outcome',
      'authorityGeneration',(v_result->>'authorityGeneration')::bigint);
  end if;
  raise exception 'matrix_invalid';
end $$;

-- ── 1.1 channel directory ────────────────────────────────────────────────────────────
-- The v1 channel result is exact-keyed and cannot gain a field. This wraps it for the 1.1
-- header: schemaVersion 2, the roster becomes memberCount, and systemKey appears only on
-- the default channel. v1's `atum.company_channel_command` is untouched.
create function atum.company_channel_command_v11(
  p_actor uuid,p_operation text,p_company uuid,p_channel uuid,p_input jsonb
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_result jsonb; v_channels jsonb;
begin
  v_result:=atum.company_channel_command(p_actor,p_operation,p_company,p_channel,p_input);
  if p_operation='list' then
    select coalesce(jsonb_agg(atum_private.company_channel_snapshot_v11(p_company,e) order by e#>>'{channel,id}'),'[]'::jsonb)
      into v_channels from jsonb_array_elements(v_result->'channels') e;
    return jsonb_build_object('schemaVersion',2,'channels',v_channels);
  end if;
  return atum_private.company_channel_snapshot_v11(p_company,v_result);
end $$;

create function atum_private.company_channel_snapshot_v11(p_company uuid,p_snapshot jsonb) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('schemaVersion',2,
    'channel',(p_snapshot->'channel')
      || case when c.system_key is null then '{}'::jsonb
              else jsonb_build_object('systemKey',c.system_key) end,
    'memberCount',jsonb_array_length(p_snapshot->'memberPrincipals'),
    'room',p_snapshot->'room')
  from atum_private.company_channels c
  where c.company=p_company and c.id=(p_snapshot#>>'{channel,id}')::uuid
$$;

-- ── The one revocation core ───────────────────────────────────────────────────────────
-- Entries leave, remove-member and account-deletion. It is never a route. Authority ends at
-- `revoking` in this transaction; `removed` follows only when no channel room needs a ban
-- witness (0197 completes the witness case). Replay is by (caller, request).
create function atum.company_member_revoke(
  p_entry text,p_caller uuid,p_company uuid,p_member uuid,p_request uuid,p_input jsonb
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  v_prior atum_private.company_revocations; v_state text; v_role text; v_generation bigint;
  v_retired boolean:=false; v_other_members boolean:=false; v_other_admin boolean:=false;
begin
  if p_entry is null or p_entry not in ('leave','remove-member','account-deletion')
    or p_caller is null or p_company is null or p_member is null or p_request is null
    or p_input is null or jsonb_typeof(p_input)<>'object' then raise exception 'matrix_invalid'; end if;
  -- A replay and its first call serialize on the same key, so a duplicate cannot
  -- slip past the prior lookup and collide on the request row.
  perform pg_advisory_xact_lock(hashtextextended(
    'company-revoke:'||p_caller::text||':'||p_request::text,248));
  select * into v_prior from atum_private.company_revocations
    where actor=p_caller and request=p_request;
  if found then
    if (v_prior.entry,v_prior.company,v_prior.member) is distinct from (p_entry,p_company,p_member)
      then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
    if p_entry='remove-member' then
      perform 1 from atum_private.company_memberships m join atum.principals h on h.id=m.member
        where m.company=p_company and m.member=p_caller and m.role='admin' and m.state='active'
          and h.state='active' for share of h;
      if not found then raise exception 'matrix_denied'; end if;
    end if;
    select retired_at is not null,generation into v_retired,v_generation
      from atum_private.company_workspaces where principal=p_company;
    if not found then raise exception 'matrix_denied'; end if;
    select state into v_state from atum_private.company_memberships
      where company=p_company and member=p_member;
    if v_state is null then return jsonb_build_object('outcome','noop'); end if;
    if v_state in ('revoking','removed') then
      return jsonb_build_object('outcome',v_state,'retired',coalesce(v_prior.retired,false),
        'authorityGeneration',v_generation);
    end if;
    -- Re-invited after the stored revocation completed: that request's answer is `removed`.
    return jsonb_build_object('outcome','removed','retired',coalesce(v_prior.retired,false),
      'authorityGeneration',v_generation);
  end if;

  select generation,retired_at is not null into v_generation,v_retired
    from atum_private.company_workspaces where principal=p_company for update;
  if not found then raise exception 'matrix_denied'; end if;
  select state,role into v_state,v_role from atum_private.company_memberships
    where company=p_company and member=p_member for update;
  if v_retired then
    if v_state is null or v_state='removed' then
      if p_entry='account-deletion' then return jsonb_build_object('outcome','noop'); end if;
      return jsonb_build_object('outcome','removed','retired',true,'authorityGeneration',v_generation);
    end if;
    if v_state='revoking' then
      return jsonb_build_object('outcome','revoking','retired',true,'authorityGeneration',v_generation);
    end if;
    raise exception 'matrix_denied';
  end if;
  if p_entry in ('leave','account-deletion') and p_caller<>p_member
    then raise exception 'matrix_denied'; end if;
  if p_entry in ('leave','account-deletion') then
    if v_state is null then
      if p_entry='account-deletion' then return jsonb_build_object('outcome','noop'); end if;
      raise exception 'matrix_denied';
    end if;
    if v_state='removed' or v_state='revoking' then
      return jsonb_build_object('outcome',v_state,'retired',false,'authorityGeneration',v_generation);
    end if;
    if v_state<>'active' then raise exception 'matrix_denied'; end if;
  else
    perform 1 from atum_private.company_memberships m join atum.principals h on h.id=m.member
      where m.company=p_company and m.member=p_caller and m.role='admin' and m.state='active'
        and h.state='active' for share of h;
    if not found then raise exception 'matrix_denied'; end if;
    if p_caller=p_member then raise exception 'matrix_invalid'; end if;
    if v_state is null then raise exception 'matrix_not_found'; end if;
    if v_state='removed' then
      return jsonb_build_object('outcome','removed','retired',false,'authorityGeneration',v_generation);
    end if;
    if v_state='revoking' then
      return jsonb_build_object('outcome','revoking','retired',false,'authorityGeneration',v_generation);
    end if;
  end if;

  -- Sole active admin with other members is blocked. A `revoking` row is still a live
  -- member (the pack lists invited, active and revoking as live): its ban witness is
  -- pending, so retirement must not archive the company out from under it. Removing
  -- someone else never retires a company; deletion names the account-deletion blocker.
  if v_state='active' and v_role='admin' then
    select exists(select 1 from atum_private.company_memberships
      where company=p_company and member<>p_member and state in ('active','invited','revoking'))
      into v_other_members;
    select exists(select 1 from atum_private.company_memberships m
      join atum.principals h on h.id=m.member
      where m.company=p_company and m.member<>p_member and m.role='admin'
        and m.state='active' and h.state='active') into v_other_admin;
    if v_other_members and not v_other_admin then
      if p_entry='account-deletion' then
        return jsonb_build_object('outcome','blocked','blocker','company_owner_with_members');
      end if;
      raise exception 'last_admin' using errcode='PT409';
    end if;
  end if;

  if exists(select 1 from atum_private.company_requests
    where actor=p_caller and request=p_request)
    then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;

  update atum_private.company_memberships set state='revoking'
    where company=p_company and member=p_member and state in ('active','invited');
  delete from atum_private.company_project_members
    where company=p_company and member=p_member;
  insert into atum_private.company_member_removal_channels(company,member,channel)
    select p_company,p_member,c.id from atum_private.company_channels c
    where c.company=p_company
    on conflict (company,member,channel) do nothing;

  if not exists(select 1 from atum_private.company_memberships
    where company=p_company and member<>p_member and state='active') then
    v_retired:=true;
    update atum_private.company_workspaces set retired_at=clock_timestamp()
      where principal=p_company;
    update atum_private.company_memberships set state='removed',accepted_at=null
      where company=p_company and member<>p_member and state='invited';
    update atum_private.company_channels set state='archived',archived_at=clock_timestamp()
      where company=p_company and state<>'archived';
  end if;

  -- A person in no channel room is removed in the same operation. "In a room" is the
  -- manager's last reconciled roster, not the existence of a room: an invited person who
  -- never joined, or one absent from the last roster, has nothing to ban. A person the
  -- manager last saw in a bound room waits for 0197's witness
  -- (atum.company_member_removal_complete).
  if not exists(select 1 from atum_private.company_channel_rooms r
    where r.company=p_company and r.room is not null
      and p_member = any(r.reconciled_members)) then
    update atum_private.company_memberships set state='removed',accepted_at=null
      where company=p_company and member=p_member and state='revoking';
  end if;

  update atum_private.company_workspaces set generation=generation+1
    where principal=p_company returning generation into v_generation;
  insert into atum_private.company_revocations(actor,request,entry,company,member,retired)
    values(p_caller,p_request,p_entry,p_company,p_member,v_retired);
  insert into atum_private.company_requests(actor,request,operation,requested_company,input,result_company)
    values(p_caller,p_request,p_entry,p_company,p_input,p_company);
  select state into v_state from atum_private.company_memberships
    where company=p_company and member=p_member;
  return jsonb_build_object('outcome',v_state,'retired',v_retired,'authorityGeneration',v_generation);
end $$;

-- ── v1 stays v1: the only change is the default channel, which v1 never projects ───────
alter function atum.company_workspace_command(uuid,text,uuid,jsonb)
  rename to company_workspace_command_v2;

create function atum.company_workspace_command(
  p_actor uuid,p_operation text,p_company uuid,p_input jsonb
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_result jsonb; v_company uuid; v_fresh boolean:=false;
begin
  if p_operation='create' and jsonb_typeof(p_input->'requestId')='string'
    and p_input->>'requestId' ~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' then
    v_fresh:=not exists(select 1 from atum_private.company_requests
      where actor=p_actor and request=(p_input->>'requestId')::uuid);
  end if;
  v_result:=atum.company_workspace_command_v2(p_actor,p_operation,p_company,p_input);
  if p_operation='create' then
    v_company:=(v_result->'company'->>'id')::uuid;
    if v_fresh then
      insert into atum_private.company_channels
        (company,display_name,visibility,state,project,created_by,system_key)
        values(v_company,'general','company','provisioning',null,p_actor,'default')
        on conflict (company) where system_key='default' do nothing;
    end if;
    perform atum_private.company_member_ref(v_company,p_actor);
  elsif p_operation='invite' and p_input ? 'memberPrincipal' then
    -- A v1-wire invite also mints the (company, person) ref, so a later 1.1 read or
    -- removal can name the same member. Idempotent for a replay.
    perform atum_private.company_member_ref(p_company,(p_input->>'memberPrincipal')::uuid);
  elsif p_operation='accept' then
    perform atum_private.company_member_ref(p_company,p_actor);
  end if;
  return v_result;
end $$;

-- ── the room work scan skips channels the controller could not plan yet ───────────────
-- 0248 seeds a default channel (hence a room row) for every company, so the manager's one
-- global scan now meets every company, not only those that created a channel. A company with
-- an active member or a pending exclusion that has no Matrix identity yet cannot be planned
-- (company_channel_context raises matrix_unavailable for it), and the Shell validates every
-- listed channel, so one such company turned the whole scan into a 503 for every company.
-- Such a channel is not due until its people are mapped; planning it directly still refuses.
create function atum_private.company_channel_mapped(p_company uuid,p_channel uuid) returns boolean
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select (select count(*) from atum_private.company_memberships cm
      join atum.principals h on h.id=cm.member
      where cm.company=p_company and cm.state='active' and h.kind='human' and h.state='active')
    = (select count(*) from (
      select cm.member from atum_private.company_memberships cm
      join atum.principals h on h.id=cm.member
      join atum_private.company_workspaces w on w.principal=cm.company
      join atum.principal_identities i on i.principal=h.id and i.issuer=w.issuer
      join atum_private.human_matrix_users hu
        on hu.principal=h.id and hu.issuer=w.issuer and hu.mas_user=i.subject
      where cm.company=p_company and cm.state='active' and h.kind='human' and h.state='active'
      group by cm.member having count(*)=1) q)
  and (select count(*) from atum_private.company_member_removal_channels r
      join atum_private.company_memberships cm on cm.company=r.company and cm.member=r.member
      where r.company=p_company and r.channel=p_channel and cm.state in ('revoking','removed'))
    = (select count(*) from (
      select r.member from atum_private.company_member_removal_channels r
      join atum_private.company_memberships cm on cm.company=r.company and cm.member=r.member
      join atum_private.company_workspaces w on w.principal=r.company
      join atum.principal_identities i on i.principal=r.member and i.issuer=w.issuer
      join atum_private.human_matrix_users hu
        on hu.principal=r.member and hu.issuer=w.issuer and hu.mas_user=i.subject
      where r.company=p_company and r.channel=p_channel and cm.state in ('revoking','removed')
      group by r.member having count(*)=1) q)
$$;
revoke all on function atum_private.company_channel_mapped(uuid,uuid) from public,anon,authenticated,service_role;


create or replace function atum.company_channel_work(
  p_controller uuid,p_credential_digest text,
  p_after_rank bigint default null,p_after_company uuid default null,
  p_after_channel uuid default null
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare m atum_private.company_channel_manager; items jsonb; next_cursor jsonb;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    or ((p_after_rank is null)!=(p_after_company is null))
    or ((p_after_rank is null)!=(p_after_channel is null))
    or p_after_rank is not null and p_after_rank<1 then
    raise exception 'matrix_denied';
  end if;
  select * into m from atum_private.company_channel_manager
    where singleton and controller=p_controller and assignment_state='active'
    for share;
  if not found then raise exception 'matrix_unavailable' using errcode='PT503'; end if;
  -- Rank every immutable channel row before filtering `due`. Reconciled rows
  -- therefore leave the work set without renumbering the cursor's surviving
  -- tail; a later channel insert is picked up by the next scan from null.
  with candidates as (
    select r.company,r.channel,r.attempt,ch.state channel_state,r.room,
      r.reconciled_authority_generation,r.reconciled_channel_generation,
      r.reconciled_manager_epoch,r.reconciled_channel_state,
      r.reconciled_members,r.reconciled_exclusions,
      row_number() over(partition by r.company order by r.channel) company_rank,
      case when r.room is null and not r.create_attempted then 'create'
        when r.room is null then 'recover' else 'reconcile' end action,
      case when r.failure_reason is not null then 'failed'
        when r.room is null and not r.create_attempted then 'not_provisioned'
        when r.room is null then 'provisioning' else 'reconciling' end room_state,
      w.generation authority_generation,ch.generation channel_generation,
      coalesce((select array_agg(cm.member order by cm.member)
        from atum_private.company_memberships cm
        join atum.principals h on h.id=cm.member
        where cm.company=r.company and cm.state='active'
          and h.kind='human' and h.state='active'),'{}'::uuid[]) members,
      coalesce((select array_agg(x.member order by x.member)
        from atum_private.company_member_removal_channels x
        join atum_private.company_memberships cm
          on cm.company=x.company and cm.member=x.member
        where x.company=r.company and x.channel=r.channel
          and cm.state in ('revoking','removed')),'{}'::uuid[]) exclusions
    from atum_private.company_channel_rooms r
    join atum_private.company_channels ch
      on ch.company=r.company and ch.id=r.channel
    join atum_private.company_workspaces w on w.principal=r.company
    join atum.principals p
      on p.id=r.company and p.kind='organization' and p.state='active'
    where atum_private.company_channel_mapped(r.company,r.channel)
  ), due as (
    select * from candidates c where
      c.room is null
      or c.reconciled_authority_generation<>c.authority_generation
      or c.reconciled_channel_generation<>c.channel_generation
      or c.reconciled_manager_epoch<>m.assignment_epoch
      or c.reconciled_channel_state is distinct from c.channel_state
      or c.reconciled_members<>c.members
      or c.reconciled_exclusions<>c.exclusions
  ), paged as (
    select * from due
    where p_after_rank is null
      or (company_rank,company,channel)>(p_after_rank,p_after_company,p_after_channel)
    order by company_rank,company,channel limit 101
  ), first_page as (
    select * from paged order by company_rank,company,channel limit 100
  )
  select coalesce(jsonb_agg(jsonb_build_object(
    'companyId',company,'channelId',channel,'attemptId',attempt,
    'managerAssignmentEpoch',m.assignment_epoch,'roomState',room_state,
    'action',action
  ) order by company_rank,company,channel),'[]'::jsonb)
  into items from first_page;

  -- Re-run the bounded key query only to emit a cursor when a 101st row exists.
  -- This is the same stable all-channel rank used by the page above.
  with candidates as (
    select r.company,r.channel,
      row_number() over(partition by r.company order by r.channel) company_rank,
      w.generation authority_generation,ch.generation channel_generation,
      coalesce((select array_agg(cm.member order by cm.member)
        from atum_private.company_memberships cm
        join atum.principals h on h.id=cm.member
        where cm.company=r.company and cm.state='active'
          and h.kind='human' and h.state='active'),'{}'::uuid[]) members,
      coalesce((select array_agg(x.member order by x.member)
        from atum_private.company_member_removal_channels x
        join atum_private.company_memberships cm
          on cm.company=x.company and cm.member=x.member
        where x.company=r.company and x.channel=r.channel
          and cm.state in ('revoking','removed')),'{}'::uuid[]) exclusions,
      r.room,r.reconciled_authority_generation,r.reconciled_channel_generation,
      r.reconciled_manager_epoch,r.reconciled_channel_state,
      r.reconciled_members,r.reconciled_exclusions,ch.state channel_state
    from atum_private.company_channel_rooms r
    join atum_private.company_channels ch
      on ch.company=r.company and ch.id=r.channel
    join atum_private.company_workspaces w on w.principal=r.company
    join atum.principals p
      on p.id=r.company and p.kind='organization' and p.state='active'
  ), due as (
    select * from candidates c where
      c.room is null
      or c.reconciled_authority_generation<>c.authority_generation
      or c.reconciled_channel_generation<>c.channel_generation
      or c.reconciled_manager_epoch<>m.assignment_epoch
      or c.reconciled_channel_state is distinct from c.channel_state
      or c.reconciled_members<>c.members
      or c.reconciled_exclusions<>c.exclusions
  ), paged as (
    select * from due
    where p_after_rank is null
      or (company_rank,company,channel)>(p_after_rank,p_after_company,p_after_channel)
    order by company_rank,company,channel limit 101
  )
  select case when count(*)>100 then (
    select jsonb_build_object('rank',company_rank,'companyId',company,'channelId',channel)
    from paged order by company_rank,company,channel offset 99 limit 1
  ) else null end into next_cursor from paged;
  return jsonb_build_object(
    'schemaVersion',1,'managerAssignmentEpoch',m.assignment_epoch,
    'channels',items,'nextCursor',next_cursor
  );
end $$;

revoke all on function atum_private.company_member_ref(uuid,uuid),
  atum_private.company_member_handle(uuid),
  atum_private.company_open(uuid),atum_private.company_role_v11(uuid,uuid),
  atum_private.company_admitted(uuid),atum_private.company_invite_budget(uuid),
  atum_private.company_invite_failed(uuid),atum_private.company_summary_v11(uuid,text),
  atum_private.company_snapshot_v11(uuid,uuid),atum_private.company_list_v11(uuid),
  atum_private.company_resolve_handle(uuid,text),
  atum_private.company_channel_snapshot_v11(uuid,jsonb),
  atum.company_workspace_command_v2(uuid,text,uuid,jsonb),
  atum.company_workspace_command(uuid,text,uuid,jsonb),
  atum.company_workspace_command_v11(uuid,text,uuid,jsonb),
  atum.company_channel_command_v11(uuid,text,uuid,uuid,jsonb),
  atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb)
  from public,anon,authenticated,service_role;
grant execute on function atum.company_workspace_command(uuid,text,uuid,jsonb),
  atum.company_workspace_command_v11(uuid,text,uuid,jsonb),
  atum.company_channel_command_v11(uuid,text,uuid,uuid,jsonb),
  atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb)
  to service_role;

commit;
