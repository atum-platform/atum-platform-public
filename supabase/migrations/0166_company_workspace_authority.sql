-- Company Workspace C1, additive to 0132 Matrix principals; no cloud/money change.
-- Spec: spec/company-workspace/v1. All provenance and grants are server-owned.
begin;

create table atum_private.company_workspaces (
  principal uuid primary key references atum.principals(id),
  issuer text not null,
  display_name text not null check(length(display_name) between 1 and 120),
  created_by uuid not null references atum.principals(id),
  generation bigint not null default 1 check(generation > 0),
  created_at timestamptz not null default clock_timestamp()
);
create table atum_private.company_memberships (
  company uuid not null references atum_private.company_workspaces(principal),
  member uuid not null references atum.principals(id),
  role text not null check(role in ('admin','member')),
  state text not null check(state in ('invited','active','revoking','removed')),
  invitation uuid not null unique default gen_random_uuid(),
  invited_by uuid not null references atum.principals(id),
  created_at timestamptz not null default clock_timestamp(),
  accepted_at timestamptz,
  primary key(company,member)
);
create index company_memberships_member on atum_private.company_memberships(member,company);
create table atum_private.company_projects (
  id uuid primary key default gen_random_uuid(),
  company uuid not null references atum_private.company_workspaces(principal),
  display_name text not null check(length(display_name) between 1 and 120),
  created_by uuid not null references atum.principals(id),
  created_at timestamptz not null default clock_timestamp(),
  unique(company,id)
);
create table atum_private.company_project_members (
  company uuid not null,
  project uuid not null,
  member uuid not null,
  primary key(company,project,member),
  foreign key(company,project) references atum_private.company_projects(company,id),
  foreign key(company,member) references atum_private.company_memberships(company,member)
);
create table atum_private.company_requests (
  actor uuid not null references atum.principals(id),
  request uuid not null,
  operation text not null,
  requested_company uuid,
  input jsonb not null,
  result_company uuid not null references atum_private.company_workspaces(principal),
  created_at timestamptz not null default clock_timestamp(),
  primary key(actor,request)
);

alter table atum_private.company_workspaces enable row level security;
alter table atum_private.company_memberships enable row level security;
alter table atum_private.company_projects enable row level security;
alter table atum_private.company_project_members enable row level security;
alter table atum_private.company_requests enable row level security;
revoke all on atum_private.company_workspaces,atum_private.company_memberships,
  atum_private.company_projects,atum_private.company_project_members,atum_private.company_requests
  from public,anon,authenticated,service_role;

create function atum_private.company_actor(p_actor uuid) returns text
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_issuer text;
begin
  select i.issuer into v_issuer from atum.principals p join atum.principal_identities i on i.principal=p.id
    where p.id=p_actor and p.kind='human' and p.state='active' for share of p;
  if not found then raise exception 'matrix_denied'; end if;
  return v_issuer;
end $$;

create function atum_private.company_role(p_actor uuid,p_company uuid) returns text
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_role text;
begin
  perform atum_private.company_actor(p_actor);
  select m.role into v_role from atum_private.company_memberships m join atum.principals p on p.id=m.company
    where m.company=p_company and m.member=p_actor and m.state='active'
      and p.kind='organization' and p.state='active' for share of p;
  if not found then raise exception 'matrix_denied'; end if;
  return v_role;
end $$;

create function atum_private.company_summary(p_actor uuid,p_company uuid) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('id',c.principal,'displayName',c.display_name,
    'role',atum_private.company_role(p_actor,p_company),'authorityGeneration',c.generation)
  from atum_private.company_workspaces c where c.principal=p_company;
$$;

create function atum_private.company_snapshot(p_actor uuid,p_company uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_role text;
begin
  perform 1 from atum_private.company_workspaces where principal=p_company for share;
  v_role := atum_private.company_role(p_actor,p_company);
  return jsonb_build_object('schemaVersion',1,'company',atum_private.company_summary(p_actor,p_company),
    'members',coalesce((select jsonb_agg(jsonb_build_object('principal',m.member,'role',m.role,'state',m.state) order by m.member)
      from atum_private.company_memberships m where m.company=p_company and (v_role='admin' or m.state='active')),'[]'::jsonb),
    'projects',coalesce((select jsonb_agg(jsonb_build_object('id',p.id,'displayName',p.display_name,
      'collaboration','not_provisioned','memberPrincipals',coalesce((select jsonb_agg(pm.member order by pm.member)
        from atum_private.company_project_members pm join atum_private.company_memberships m
        on m.company=pm.company and m.member=pm.member join atum.principals h on h.id=m.member
        where pm.company=p_company and pm.project=p.id and m.state='active' and h.state='active'),'[]'::jsonb)) order by p.id)
      from atum_private.company_projects p where p.company=p_company and exists(select 1
        from atum_private.company_project_members pm where pm.company=p_company and pm.project=p.id and pm.member=p_actor)),'[]'::jsonb));
end $$;

create function atum.company_workspace_command(p_actor uuid,p_operation text,p_company uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  v_issuer text := atum_private.company_actor(p_actor);
  v_company uuid := p_company;
  v_request uuid; v_member uuid; v_project uuid; v_invitation uuid;
  v_name text; v_role text; v_keys text[]; v_prior atum_private.company_requests;
  v_generation bigint; v_affected integer := 0;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or octet_length(p_input::text)>8192
    or p_operation is null then raise exception 'matrix_invalid'; end if;
  if p_operation='list' then
    if p_company is not null or p_input<>'{}'::jsonb then raise exception 'matrix_invalid'; end if;
    return jsonb_build_object('schemaVersion',1,
      'companies',coalesce((select jsonb_agg(atum_private.company_summary(p_actor,m.company) order by m.company)
        from atum_private.company_memberships m join atum.principals p on p.id=m.company
        where m.member=p_actor and m.state='active' and p.state='active'),'[]'::jsonb),
      'invitations',coalesce((select jsonb_agg(jsonb_build_object('id',m.invitation,'companyId',m.company,
        'displayName',c.display_name,'role',m.role) order by m.company)
        from atum_private.company_memberships m join atum_private.company_workspaces c on c.principal=m.company
        join atum.principals p on p.id=m.company where m.member=p_actor and m.state='invited' and p.state='active'),'[]'::jsonb));
  end if;
  if p_operation='read' then
    if p_company is null or p_input<>'{}'::jsonb then raise exception 'matrix_invalid'; end if;
    return atum_private.company_snapshot(p_actor,p_company);
  end if;
  v_keys := case p_operation
    when 'create' then array['requestId','displayName']
    when 'invite' then array['requestId','memberPrincipal','role']
    when 'accept' then array['requestId','invitationId']
    when 'remove-member' then array['requestId','memberPrincipal']
    when 'create-project' then array['requestId','displayName']
    when 'project-member' then array['requestId','projectId','memberPrincipal','included'] end;
  if v_keys is null or (select count(*) from jsonb_object_keys(p_input))<>cardinality(v_keys)
    or not p_input ?& v_keys or jsonb_typeof(p_input->'requestId')<>'string'
    or (p_input->>'requestId') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or (p_operation='create')<>(p_company is null) then raise exception 'matrix_invalid'; end if;
  v_request := (p_input->>'requestId')::uuid;
  -- A shared quota lock makes cross-company invitations respect the per-person
  -- bound. Only company creation/invitation use this short control-plane lock.
  if p_operation in ('create','invite') then
    perform pg_advisory_xact_lock(hashtextextended('company-membership-cap',164));
  end if;
  -- Serialize the actor's request/creation limit before locking one company row.
  perform pg_advisory_xact_lock(hashtextextended('company-actor:'||p_actor::text,164));
  select * into v_prior from atum_private.company_requests where actor=p_actor and request=v_request;
  if found then
    if (v_prior.operation,v_prior.requested_company,v_prior.input) is distinct from (p_operation,p_company,p_input)
      then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
    v_company := v_prior.result_company;
  end if;
  if v_company is not null then
    select generation into v_generation from atum_private.company_workspaces where principal=v_company for update;
    if not found then raise exception 'matrix_denied'; end if;
    if p_operation='accept' then
      perform 1 from atum.principals where id=v_company and kind='organization' and state='active';
      if not found then raise exception 'matrix_denied'; end if;
    else v_role := atum_private.company_role(p_actor,v_company); end if;
  end if;
  if v_prior.actor is null then
    if p_operation in ('create','create-project') then
      if jsonb_typeof(p_input->'displayName')<>'string' then raise exception 'matrix_invalid'; end if;
      v_name := btrim(p_input->>'displayName');
      if length(v_name) not between 1 and 120 or v_name ~ '[[:cntrl:]]' then raise exception 'matrix_invalid'; end if;
    end if;
    if p_operation in ('invite','remove-member','project-member') then
      if v_role<>'admin' then raise exception 'matrix_denied'; end if;
      if jsonb_typeof(p_input->'memberPrincipal')<>'string' or
        (p_input->>'memberPrincipal') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' then raise exception 'matrix_invalid'; end if;
      v_member := (p_input->>'memberPrincipal')::uuid;
    end if;
    case p_operation
      when 'create' then
        if (select count(*) from atum_private.company_workspaces where created_by=p_actor)>=10
          then raise exception 'matrix_company_limit' using errcode='PT429', detail='86400'; end if;
        if (select count(*) from atum_private.company_memberships where member=p_actor)>=100
          then raise exception 'matrix_company_limit' using errcode='PT429', detail='86400'; end if;
        insert into atum.principals(kind) values('organization') returning id into v_company;
        insert into atum_private.company_workspaces(principal,issuer,display_name,created_by)
          values(v_company,v_issuer,v_name,p_actor);
        insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at)
          values(v_company,p_actor,'admin','active',p_actor,clock_timestamp());
      when 'invite' then
        if jsonb_typeof(p_input->'role')<>'string' or p_input->>'role' not in ('admin','member') then raise exception 'matrix_invalid'; end if;
        perform 1 from atum.principals p join atum.principal_identities i on i.principal=p.id
          where p.id=v_member and p.kind='human' and p.state='active'
            and i.issuer=(select issuer from atum_private.company_workspaces where principal=v_company) for share of p;
        if not found then raise exception 'matrix_denied'; end if;
        if exists(select 1 from atum_private.company_memberships where company=v_company and member=v_member)
          then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
        if (select count(*) from atum_private.company_memberships where company=v_company)>=100
          or (select count(*) from atum_private.company_memberships where member=v_member)>=100
          then raise exception 'matrix_company_limit' using errcode='PT429',detail='86400'; end if;
        insert into atum_private.company_memberships(company,member,role,state,invited_by)
          values(v_company,v_member,p_input->>'role','invited',p_actor);
      when 'accept' then
        if jsonb_typeof(p_input->'invitationId')<>'string' or
          (p_input->>'invitationId') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' then raise exception 'matrix_invalid'; end if;
        v_invitation := (p_input->>'invitationId')::uuid;
        update atum_private.company_memberships set state='active',accepted_at=clock_timestamp()
          where company=v_company and member=p_actor and invitation=v_invitation and state='invited';
        if not found then raise exception 'matrix_denied'; end if;
      when 'remove-member' then
        perform 1 from atum_private.company_memberships where company=v_company and member=v_member and state in ('active','invited');
        if not found then raise exception 'matrix_denied'; end if;
        perform 1 from atum.principals h join atum_private.company_memberships m on m.member=h.id
          where m.company=v_company and m.member<>v_member and m.role='admin' and m.state='active' and h.state='active' for share of h;
        if exists(select 1 from atum_private.company_memberships where company=v_company and member=v_member and role='admin' and state='active')
          and not exists(select 1 from atum_private.company_memberships m join atum.principals h on h.id=m.member
            where m.company=v_company and m.member<>v_member and m.role='admin' and m.state='active' and h.state='active')
          then raise exception 'matrix_denied'; end if;
        update atum_private.company_memberships set state='revoking' where company=v_company and member=v_member;
      when 'create-project' then
        if v_role<>'admin' then raise exception 'matrix_denied'; end if;
        if (select count(*) from atum_private.company_projects where company=v_company)>=100
          then raise exception 'matrix_company_limit' using errcode='PT429',detail='86400'; end if;
        insert into atum_private.company_projects(company,display_name,created_by) values(v_company,v_name,p_actor) returning id into v_project;
        insert into atum_private.company_project_members values(v_company,v_project,p_actor);
      when 'project-member' then
        if jsonb_typeof(p_input->'projectId')<>'string' or
          (p_input->>'projectId') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
          or jsonb_typeof(p_input->'included')<>'boolean' then raise exception 'matrix_invalid'; end if;
        v_project := (p_input->>'projectId')::uuid;
        perform 1 from atum_private.company_projects where company=v_company and id=v_project;
        if not found then raise exception 'matrix_not_found'; end if;
        if (p_input->>'included')::boolean then
          perform 1 from atum_private.company_memberships m join atum.principals h on h.id=m.member
            where m.company=v_company and m.member=v_member and m.state='active' and h.state='active';
          if not found then raise exception 'matrix_denied'; end if;
          insert into atum_private.company_project_members values(v_company,v_project,v_member) on conflict do nothing;
        else delete from atum_private.company_project_members where company=v_company and project=v_project and member=v_member; end if;
        get diagnostics v_affected = row_count;
      else raise exception 'matrix_invalid';
    end case;
    if p_operation<>'create' and (p_operation<>'project-member' or v_affected>0) then
      update atum_private.company_workspaces set generation=generation+1 where principal=v_company;
    end if;
    insert into atum_private.company_requests(actor,request,operation,requested_company,input,result_company)
      values(p_actor,v_request,p_operation,p_company,p_input,v_company);
  end if;
  if p_operation='remove-member' then
    return jsonb_build_object('schemaVersion',1,'companyId',v_company,'memberPrincipal',p_input->>'memberPrincipal',
      'state','revoking','authorityGeneration',(select generation from atum_private.company_workspaces where principal=v_company));
  end if;
  return atum_private.company_snapshot(p_actor,v_company);
end $$;

create function atum.company_project_authority(p_actor uuid,p_company uuid,p_project uuid,p_generation bigint) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_generation bigint;
begin
  select generation into v_generation from atum_private.company_workspaces where principal=p_company for share;
  perform atum_private.company_role(p_actor,p_company);
  if p_generation is null or p_generation<>v_generation or not exists(select 1 from atum_private.company_project_members
    where company=p_company and project=p_project and member=p_actor) then raise exception 'matrix_denied'; end if;
  return jsonb_build_object('companyId',p_company,'projectId',p_project,'authorityGeneration',v_generation,
    'memberPrincipals',coalesce((select jsonb_agg(m.member order by m.member)
      from atum_private.company_project_members pm join atum_private.company_memberships m on m.company=pm.company and m.member=pm.member
      join atum.principals h on h.id=m.member where pm.company=p_company and pm.project=p_project and m.state='active' and h.state='active'),'[]'::jsonb));
end $$;

revoke all on function atum_private.company_actor(uuid),atum_private.company_role(uuid,uuid),
  atum_private.company_summary(uuid,uuid),atum_private.company_snapshot(uuid,uuid),
  atum.company_workspace_command(uuid,text,uuid,jsonb),atum.company_project_authority(uuid,uuid,uuid,bigint)
  from public,anon,authenticated,service_role;
grant execute on function atum.company_workspace_command(uuid,text,uuid,jsonb),atum.company_project_authority(uuid,uuid,uuid,bigint) to service_role;
commit;
