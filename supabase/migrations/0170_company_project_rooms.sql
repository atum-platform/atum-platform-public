-- Company room C1/C2 boundary. Trusted provisioning only, no personal grants,
-- Matrix tokens, messages, model calls, wallet movement or customer activation.
begin;

create table atum_private.company_room_services (
  company uuid not null references atum_private.company_workspaces(principal),
  role text not null check(role in ('manager','cos')),
  principal uuid not null unique references atum.principals(id),
  issuer text not null,
  mas_user text not null check(mas_user ~ '^[A-Za-z0-9]{1,64}$'),
  matrix_user text not null check(matrix_user ~ '^@[^[:space:]:]{1,255}:[^[:space:]]{1,255}$'),
  controller uuid not null references atum_private.cloud_controllers(id),
  primary key(company,role), unique(issuer,mas_user), unique(issuer,matrix_user)
);
create table atum_private.company_project_rooms (
  company uuid not null,
  project uuid not null,
  attempt uuid not null unique default gen_random_uuid(),
  create_attempted boolean not null default false,
  room text unique check(room ~ '^![^[:space:]:]{1,255}:[^[:space:]]{1,255}$'),
  reconciled_generation bigint not null default 0 check(reconciled_generation >= 0),
  reconciled_members uuid[] not null default '{}',
  primary key(company,project),
  foreign key(company,project) references atum_private.company_projects(company,id),
  check(room is null or create_attempted)
);
alter table atum_private.company_room_services enable row level security;
alter table atum_private.company_project_rooms enable row level security;
revoke all on atum_private.company_room_services,atum_private.company_project_rooms from public,anon,authenticated,service_role;

-- Like matrix_assign_agent, this operator API accepts an exact MAS account
-- verified externally. No human/client HTTP route exposes it. Identities are
-- distinct from employee assistants, and cannot resolve as human principals.
create function atum.company_room_service_assign(p_company uuid,p_role text,p_issuer text,
  p_mas_user text,p_matrix_user text,p_controller uuid) returns uuid
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare s atum_private.company_room_services; v_id uuid; v_issuer text;
begin
  if p_role is null or p_role not in ('manager','cos') or p_mas_user is null
    or p_mas_user !~ '^[A-Za-z0-9]{1,64}$' or p_matrix_user is null
    or p_matrix_user !~ '^@[^[:space:]:]{1,255}:[^[:space:]]{1,255}$' then raise exception 'matrix_invalid'; end if;
  -- Same identity lock as 0132: a service cannot acquire a second human identity.
  perform pg_advisory_xact_lock(hashtextextended(jsonb_build_array(p_issuer,p_mas_user)::text,132));
  select issuer into v_issuer from atum_private.company_workspaces where principal=p_company for update;
  perform 1 from atum.principals where id=p_company and kind='organization' and state='active' for share;
  if not found or v_issuer is distinct from p_issuer then raise exception 'matrix_denied'; end if;
  perform 1 from atum_private.cloud_controllers where id=p_controller and active and retired_at is null;
  if not found then raise exception 'matrix_denied'; end if;
  select * into s from atum_private.company_room_services where company=p_company and role=p_role;
  if found then
    if (s.issuer,s.mas_user,s.matrix_user,s.controller) is distinct from (p_issuer,p_mas_user,p_matrix_user,p_controller)
      then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
    return s.principal;
  end if;
  if exists(select 1 from atum.principal_identities where issuer=p_issuer and subject=p_mas_user)
    or exists(select 1 from atum.matrix_agents where issuer=p_issuer and (mas_user=p_mas_user or matrix_user=p_matrix_user))
    or exists(select 1 from atum_private.company_room_services where issuer=p_issuer and (mas_user=p_mas_user or matrix_user=p_matrix_user))
    then raise exception 'matrix_denied'; end if;
  insert into atum.principals(kind) values('agent') returning id into v_id;
  insert into atum.principal_identities(issuer,subject,principal) values(p_issuer,p_mas_user,v_id);
  insert into atum_private.company_room_services values(p_company,p_role,v_id,p_issuer,p_mas_user,p_matrix_user,p_controller);
  update atum_private.company_workspaces set generation=generation+1 where principal=p_company;
  return v_id;
end $$;

-- Lock the C1 workspace before service/room state. Membership changes serialize
-- here; current generation is compared, never trusted from an embedded token.
create function atum_private.company_room_context(p_controller uuid,p_digest text,p_company uuid,p_project uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.company_workspaces; p atum_private.company_projects;
  m atum_private.company_room_services; s atum_private.company_room_services;
begin
  if not atum_private.cloud_controller_current(p_controller,p_digest) then raise exception 'matrix_denied'; end if;
  select * into c from atum_private.company_workspaces where principal=p_company for share;
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum.principals where id=p_company and kind='organization' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into p from atum_private.company_projects where company=p_company and id=p_project;
  if not found then raise exception 'matrix_not_found'; end if;
  select * into m from atum_private.company_room_services where company=p_company and role='manager' and controller=p_controller;
  select * into s from atum_private.company_room_services where company=p_company and role='cos' and controller=p_controller;
  if m.principal is null or s.principal is null or m.issuer<>c.issuer or s.issuer<>c.issuer then raise exception 'matrix_denied'; end if;
  perform 1 from atum.principals where id in (m.principal,s.principal) and kind='agent' and state='active' order by id for share;
  if (select count(*) from atum.principals where id in (m.principal,s.principal) and kind='agent' and state='active')<>2
    then raise exception 'matrix_denied'; end if;
  -- A suspended human is never included, even without a C1 membership mutation.
  perform 1 from atum.principals h join atum_private.company_project_members pm on pm.member=h.id
    join atum_private.company_memberships cm on cm.company=pm.company and cm.member=pm.member
    where pm.company=p_company and pm.project=p_project and cm.state='active' and h.kind='human' and h.state='active'
    order by h.id for share of h;
  return jsonb_build_object('schemaVersion',1,'companyId',p_company,'projectId',p_project,
    'authorityGeneration',c.generation,'displayName',p.display_name,'issuer',c.issuer,
    'managerPrincipal',m.principal,'managerMasUser',m.mas_user,'managerUserId',m.matrix_user,
    'servicePrincipal',s.principal,'serviceMasUser',s.mas_user,'serviceUserId',s.matrix_user,
    'members',coalesce((select jsonb_agg(jsonb_build_object('principal',h.id,'masUser',i.subject) order by h.id)
      from atum_private.company_project_members pm join atum_private.company_memberships cm on cm.company=pm.company and cm.member=pm.member
      join atum.principals h on h.id=pm.member join atum.principal_identities i on i.principal=h.id
      where pm.company=p_company and pm.project=p_project and cm.state='active' and h.kind='human' and h.state='active' and i.issuer=c.issuer),'[]'::jsonb));
end $$;

create function atum.company_room_controller(p_controller uuid,p_credential_digest text,p_company uuid,p_project uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v jsonb; r atum_private.company_project_rooms; op text; keys text[]; g bigint; v_room text; v_allowed boolean;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or octet_length(p_input::text)>8192 then raise exception 'matrix_invalid'; end if;
  if jsonb_typeof(p_input->'operation')<>'string' then raise exception 'matrix_invalid'; end if;
  op := p_input->>'operation';
  keys := case op when 'plan' then array['operation']
    when 'invalidate' then array['operation']
    when 'begin-create' then array['operation','attemptId','authorityGeneration']
    when 'bind' then array['operation','attemptId','roomId']
    when 'reconciled' then array['operation','attemptId','roomId','authorityGeneration','memberPrincipals'] end;
  if keys is null or not p_input ?& keys or (select count(*) from jsonb_object_keys(p_input))<>cardinality(keys)
    then raise exception 'matrix_invalid'; end if;
  v := atum_private.company_room_context(p_controller,p_credential_digest,p_company,p_project);
  g := (v->>'authorityGeneration')::bigint;
  insert into atum_private.company_project_rooms(company,project) values(p_company,p_project) on conflict do nothing;
  select * into r from atum_private.company_project_rooms where company=p_company and project=p_project for update;
  if op not in ('plan','invalidate') then
    if jsonb_typeof(p_input->'attemptId')<>'string' or p_input->>'attemptId'<>r.attempt::text then raise exception 'matrix_denied'; end if;
    if op in ('begin-create','reconciled') and (jsonb_typeof(p_input->'authorityGeneration')<>'number' or
      p_input->'authorityGeneration'<>to_jsonb(g)) then raise exception 'matrix_denied'; end if;
  end if;
  if op in ('bind','reconciled') then
    v_room := p_input->>'roomId';
    if jsonb_typeof(p_input->'roomId')<>'string' or v_room !~ '^![^[:space:]:]{1,255}:[^[:space:]]{1,255}$'
      then raise exception 'matrix_invalid'; end if;
    if not r.create_attempted or (r.room is not null and r.room<>v_room) then raise exception 'matrix_denied'; end if;
  end if;
  if op='invalidate' then
    -- Only the trusted controller adapter issues this internal operation after
    -- observing an inactive MAS human. It changes no C1 membership or person
    -- state; it merely withdraws an old full-roster readiness witness.
    update atum_private.company_project_rooms set reconciled_generation=0
      where company=p_company and project=p_project and reconciled_generation<>0;
    r.reconciled_generation := 0;
  elsif op='begin-create' then
    v_allowed := not r.create_attempted;
    if v_allowed then update atum_private.company_project_rooms set create_attempted=true where company=p_company and project=p_project; end if;
    -- Only the once-observed true reply allows a Matrix create POST. A lost
    -- begin reply or create reply is recovery-only, never a second creation.
    return jsonb_build_object('schemaVersion',1,'attemptId',r.attempt,'createAllowed',v_allowed);
  elsif op='bind' then
    if r.room is null then
      update atum_private.company_project_rooms set room=v_room where company=p_company and project=p_project;
      r.room := v_room;
    end if;
  elsif op='reconciled' then
    if r.room is distinct from v_room or jsonb_typeof(p_input->'memberPrincipals')<>'array'
      or p_input->'memberPrincipals' is distinct from coalesce((select jsonb_agg(e->'principal' order by e->>'principal')
        from jsonb_array_elements(v->'members') e),'[]'::jsonb) then raise exception 'matrix_denied'; end if;
    update atum_private.company_project_rooms set reconciled_generation=g,
      reconciled_members=coalesce((select array_agg((e->>'principal')::uuid order by e->>'principal')
        from jsonb_array_elements(v->'members') e),'{}'::uuid[])
      where company=p_company and project=p_project;
    r.reconciled_generation := g;
  end if;
  return v || jsonb_build_object('attemptId',r.attempt,'createState',case when r.room is not null then 'bound'
    when r.create_attempted then 'unknown' else 'new' end,'roomId',r.room,
    'reconciledGeneration',r.reconciled_generation);
end $$;

-- Membership changes or human suspension invalidate this readiness projection.
-- The roster witness is rechecked separately by the provider before publication.
create function atum.company_project_room(p_actor uuid,p_company uuid,p_project uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare g bigint; r atum_private.company_project_rooms; ready boolean; a jsonb;
begin
  select generation into g from atum_private.company_workspaces where principal=p_company for share;
  a := atum.company_project_authority(p_actor,p_company,p_project,g);
  select * into r from atum_private.company_project_rooms where company=p_company and project=p_project;
  ready := r.room is not null and r.reconciled_generation=g and
    to_jsonb(r.reconciled_members)=a->'memberPrincipals' and
    (select count(*) from atum_private.company_room_services s join atum.principals p on p.id=s.principal
      join atum_private.cloud_controllers c on c.id=s.controller where s.company=p_company and p.kind='agent' and p.state='active'
      and c.active and c.retired_at is null)=2;
  return jsonb_build_object('schemaVersion',1,'companyId',p_company,'projectId',p_project,'authorityGeneration',g,
    'state',case when ready then 'ready' when r.create_attempted then 'reconciling' else 'not_provisioned' end,
    'roomId',case when ready then r.room else null end);
end $$;

revoke all on function atum.company_room_service_assign(uuid,text,text,text,text,uuid),
  atum_private.company_room_context(uuid,text,uuid,uuid),atum.company_room_controller(uuid,text,uuid,uuid,jsonb),
  atum.company_project_room(uuid,uuid,uuid) from public,anon,authenticated,service_role;
grant execute on function atum.company_room_service_assign(uuid,text,text,text,text,uuid),
  atum.company_room_controller(uuid,text,uuid,uuid,jsonb),atum.company_project_room(uuid,uuid,uuid) to service_role;
commit;
