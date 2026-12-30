-- Team Space T0/T1: logical company channels, independent of projects.
-- Matrix room identity is bound later; this migration creates no room, user,
-- credential, model invocation, wallet movement, or production activation.
begin;

create table atum_private.company_channels (
  id uuid primary key default gen_random_uuid(),
  company uuid not null references atum_private.company_workspaces(principal),
  display_name text not null check (
    length(display_name) between 1 and 80
    and display_name = btrim(display_name)
    and display_name !~ '[[:cntrl:]]'
  ),
  visibility text not null default 'company' check (visibility = 'company'),
  state text not null default 'provisioning' check (state in ('provisioning','active','archived')),
  project uuid,
  generation bigint not null default 1 check (generation > 0),
  created_by uuid not null references atum.principals(id),
  created_at timestamptz not null default clock_timestamp(),
  archived_at timestamptz,
  unique (company,id),
  unique (company,display_name),
  foreign key (company,project) references atum_private.company_projects(company,id),
  check ((state='archived')=(archived_at is not null))
);
create index company_channels_company_state_idx
  on atum_private.company_channels(company,state,id);
create index company_channels_project_idx
  on atum_private.company_channels(company,project) where project is not null;
create index company_channels_created_by_idx
  on atum_private.company_channels(created_by);

create table atum_private.company_channel_requests (
  actor uuid not null references atum.principals(id),
  request uuid not null,
  operation text not null check (operation in ('create','archive','restore')),
  company uuid not null references atum_private.company_workspaces(principal),
  requested_channel uuid,
  input jsonb not null,
  result_channel uuid not null,
  created_at timestamptz not null default clock_timestamp(),
  primary key(actor,request),
  foreign key(company,result_channel) references atum_private.company_channels(company,id)
);
create index company_channel_requests_company_result_idx
  on atum_private.company_channel_requests(company,result_channel);

alter table atum_private.company_channels enable row level security;
alter table atum_private.company_channel_requests enable row level security;
revoke all on atum_private.company_channels,atum_private.company_channel_requests
  from public,anon,authenticated,service_role;

create function atum_private.company_channel_projection(
  p_actor uuid,p_company uuid,p_channel uuid
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.company_channels; authority_generation bigint;
begin
  perform atum_private.company_role(p_actor,p_company);
  select * into c from atum_private.company_channels
    where company=p_company and id=p_channel;
  if not found then raise exception 'matrix_not_found'; end if;
  select generation into authority_generation
    from atum_private.company_workspaces where principal=p_company;
  return jsonb_build_object(
    'schemaVersion',1,
    'channel',jsonb_build_object(
      'id',c.id,'companyId',c.company,'displayName',c.display_name,
      'visibility',c.visibility,'state',c.state,'projectId',c.project,
      'authorityGeneration',authority_generation,'channelGeneration',c.generation
    ),
    'memberPrincipals',coalesce((
      select jsonb_agg(m.member order by m.member)
      from atum_private.company_memberships m
      join atum.principals p on p.id=m.member
      where m.company=p_company and m.state='active'
        and p.kind='human' and p.state='active'
    ),'[]'::jsonb),
    'room',jsonb_build_object('state','not_provisioned','roomId',null)
  );
end $$;

create function atum.company_channel_command(
  p_actor uuid,p_operation text,p_company uuid,p_channel uuid,p_input jsonb
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare role_name text; request_id uuid; name_value text; project_id uuid;
  prior atum_private.company_channel_requests; channel_id uuid:=p_channel;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or octet_length(p_input::text)>4096 or p_company is null then
    raise exception 'matrix_invalid';
  end if;
  role_name:=atum_private.company_role(p_actor,p_company);

  if p_operation='list' then
    if p_channel is not null or p_input<>'{}'::jsonb then raise exception 'matrix_invalid'; end if;
    return jsonb_build_object('schemaVersion',1,'channels',coalesce((
      select jsonb_agg(atum_private.company_channel_projection(p_actor,p_company,c.id) order by c.id)
      from atum_private.company_channels c where c.company=p_company
    ),'[]'::jsonb));
  end if;
  if p_operation='read' then
    if p_channel is null or p_input<>'{}'::jsonb then raise exception 'matrix_invalid'; end if;
    return atum_private.company_channel_projection(p_actor,p_company,p_channel);
  end if;
  if p_operation not in ('create','archive','restore')
    or jsonb_typeof(p_input->'requestId')<>'string'
    or p_input->>'requestId' !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' then
    raise exception 'matrix_invalid';
  end if;
  if role_name<>'admin' then raise exception 'matrix_denied'; end if;
  request_id:=(p_input->>'requestId')::uuid;
  perform pg_advisory_xact_lock(hashtextextended('company-channel-actor:'||p_actor::text,174));
  perform 1 from atum_private.company_workspaces where principal=p_company for update;
  select * into prior from atum_private.company_channel_requests
    where actor=p_actor and request=request_id;
  if found then
    if (prior.operation,prior.company,prior.requested_channel,prior.input)
      is distinct from (p_operation,p_company,p_channel,p_input) then
      raise exception 'matrix_request_conflict' using errcode='PT409';
    end if;
    return atum_private.company_channel_projection(p_actor,p_company,prior.result_channel);
  end if;

  if p_operation='create' then
    if p_channel is not null or not p_input ? 'displayName'
      or (select count(*) from jsonb_object_keys(p_input)) not in (2,3)
      or not p_input ?& array['requestId','displayName']
      or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('requestId','displayName','projectId'))
      or jsonb_typeof(p_input->'displayName')<>'string' then raise exception 'matrix_invalid'; end if;
    name_value:=p_input->>'displayName';
    if length(name_value) not between 1 and 80 or name_value<>btrim(name_value)
      or name_value ~ '[[:cntrl:]]' then raise exception 'matrix_invalid'; end if;
    if p_input ? 'projectId' then
      if jsonb_typeof(p_input->'projectId')<>'string'
        or p_input->>'projectId' !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' then
        raise exception 'matrix_invalid';
      end if;
      project_id:=(p_input->>'projectId')::uuid;
      perform 1 from atum_private.company_projects p
        join atum_private.company_project_members pm
          on pm.company=p.company and pm.project=p.id and pm.member=p_actor
        where p.company=p_company and p.id=project_id;
      if not found then raise exception 'matrix_denied'; end if;
    end if;
    if (select count(*) from atum_private.company_channels where company=p_company)>=100 then
      raise exception 'matrix_company_limit' using errcode='PT429',detail='86400';
    end if;
    if exists(select 1 from atum_private.company_channels
      where company=p_company and display_name=name_value) then
      raise exception 'matrix_request_conflict' using errcode='PT409';
    end if;
    insert into atum_private.company_channels(company,display_name,project,created_by)
      values(p_company,name_value,project_id,p_actor) returning id into channel_id;
  else
    if p_channel is null or (select count(*) from jsonb_object_keys(p_input))<>1 then
      raise exception 'matrix_invalid';
    end if;
    perform 1 from atum_private.company_channels
      where company=p_company and id=p_channel for update;
    if not found then raise exception 'matrix_not_found'; end if;
    if p_operation='archive' then
      update atum_private.company_channels
        set state='archived',generation=generation+1,archived_at=clock_timestamp()
        where company=p_company and id=p_channel and state='active';
    else
      update atum_private.company_channels
        set state='active',generation=generation+1,archived_at=null
        where company=p_company and id=p_channel and state='archived';
    end if;
    if not found then
      raise exception 'matrix_request_conflict' using errcode='PT409';
    end if;
  end if;

  insert into atum_private.company_channel_requests(
    actor,request,operation,company,requested_channel,input,result_channel
  ) values(p_actor,request_id,p_operation,p_company,p_channel,p_input,channel_id);
  return atum_private.company_channel_projection(p_actor,p_company,channel_id);
end $$;

revoke all on function atum_private.company_channel_projection(uuid,uuid,uuid),
  atum.company_channel_command(uuid,text,uuid,uuid,jsonb)
  from public,anon,authenticated,service_role;
grant execute on function atum.company_channel_command(uuid,text,uuid,uuid,jsonb)
  to service_role;

commit;
