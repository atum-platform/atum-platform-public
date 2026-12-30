-- Team Space T3b1: server-owned project source selection and durable withdrawal.
-- No reader, protected content, model call, brief, deployment or activation.
begin;

create table atum_private.company_project_source_sets (
  company uuid not null,
  project uuid not null,
  generation bigint not null default 0 check (generation between 0 and 9007199254740991),
  updated_at timestamptz not null default clock_timestamp(),
  primary key (company,project),
  foreign key (company,project) references atum_private.company_projects(company,id)
);

create table atum_private.company_project_sources (
  id uuid primary key default gen_random_uuid(),
  company uuid not null,
  project uuid not null,
  kind text not null check (kind in ('channel','company_file')),
  channel uuid not null,
  file uuid,
  file_revision integer,
  state text not null default 'active' check (state in ('active','withdrawn')),
  enrolled_by uuid not null references atum.principals(id),
  enrolled_at timestamptz not null default clock_timestamp(),
  withdrawn_by uuid references atum.principals(id),
  withdrawn_at timestamptz,
  generation bigint not null check (generation between 1 and 9007199254740991),
  unique (company,project,id),
  foreign key (company,project) references atum_private.company_project_source_sets(company,project),
  foreign key (company,channel) references atum_private.company_channels(company,id),
  foreign key (company,channel,file) references atum_private.company_drive_files(company,channel,id),
  check ((kind='channel' and file is null and file_revision is null)
    or (kind='company_file' and file is not null and file_revision=1)),
  check ((state='withdrawn')=(withdrawn_at is not null)),
  check ((withdrawn_by is null)=(withdrawn_at is null))
);
create unique index company_project_sources_channel_identity_idx
  on atum_private.company_project_sources(company,project,channel)
  where kind='channel';
create unique index company_project_sources_file_identity_idx
  on atum_private.company_project_sources(company,project,file,file_revision)
  where kind='company_file';
create unique index company_project_sources_one_active_kind_idx
  on atum_private.company_project_sources(company,project,kind)
  where state='active';
create index company_project_sources_project_idx
  on atum_private.company_project_sources(company,project,enrolled_at,id);

create table atum_private.company_project_source_requests (
  actor uuid not null references atum.principals(id),
  request uuid not null,
  company uuid not null,
  project uuid not null,
  operation text not null check (operation in ('include_channel','include_file','withdraw')),
  input jsonb not null,
  result_generation bigint not null check (result_generation between 1 and 9007199254740991),
  created_at timestamptz not null default clock_timestamp(),
  primary key (actor,request),
  foreign key (company,project) references atum_private.company_project_source_sets(company,project)
);
create index company_project_source_requests_project_idx
  on atum_private.company_project_source_requests(company,project,created_at,request);

alter table atum_private.company_project_source_sets enable row level security;
alter table atum_private.company_project_sources enable row level security;
alter table atum_private.company_project_source_requests enable row level security;
revoke all on atum_private.company_project_source_sets,
  atum_private.company_project_sources,atum_private.company_project_source_requests
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum_private.company_project_source_authority(
  p_actor uuid,p_company uuid,p_project uuid,p_require_admin boolean
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare role_name text; authority_generation bigint;
begin
  role_name:=atum_private.company_role(p_actor,p_company);
  select w.generation into authority_generation
    from atum_private.company_workspaces w
    join atum_private.company_projects p on p.company=w.principal
    join atum_private.company_project_members pm
      on pm.company=p.company and pm.project=p.id and pm.member=p_actor
    where w.principal=p_company and p.id=p_project
    for share of w,p;
  if not found or p_require_admin and role_name<>'admin' then
    raise exception 'matrix_denied';
  end if;
  return jsonb_build_object('role',role_name,'authorityGeneration',authority_generation);
end $$;

create function atum_private.company_project_sources_document(
  p_actor uuid,p_company uuid,p_project uuid
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare authority jsonb; source_generation bigint; eligible_channels jsonb;
  eligible_files jsonb; sources_value jsonb; retained_count integer;
begin
  authority:=atum_private.company_project_source_authority(p_actor,p_company,p_project,false);
  select coalesce(s.generation,0) into source_generation
    from (select 1) seed
    left join atum_private.company_project_source_sets s
      on s.company=p_company and s.project=p_project;

  select coalesce(jsonb_agg(q.value order by q.channel_id),'[]'::jsonb)
    into eligible_channels
    from (
      select c.id channel_id,jsonb_build_object(
        'channelId',c.id,'displayName',c.display_name,'state','ready'
      ) value
      from atum_private.company_channels c
      where c.company=p_company and c.project=p_project and c.state='active'
        and atum_private.company_channel_projection(p_actor,p_company,c.id)#>>'{room,state}'='ready'
      order by c.id
      limit 101
    ) q;
  if jsonb_array_length(eligible_channels)>100 then
    raise exception 'matrix_limit' using errcode='PT429',detail='3600';
  end if;

  select coalesce(jsonb_agg(q.value order by q.published_at,q.file_id),'[]'::jsonb)
    into eligible_files
    from (
      select f.id file_id,f.published_at,jsonb_build_object(
        'file',atum_private.company_drive_file_ref(f),'channelId',f.channel,
        'eventId',f.event,'publishedAt',f.published_at
      ) value
      from atum_private.company_drive_files f
      join atum_private.company_channels c
        on c.company=f.company and c.id=f.channel
      where f.company=p_company and c.project=p_project and c.state='active'
        and f.state='published' and f.revision=1
        and atum_private.company_channel_projection(p_actor,p_company,c.id)#>>'{room,state}'='ready'
      order by f.published_at,f.id
      limit 101
    ) q;
  if jsonb_array_length(eligible_files)>100 then
    raise exception 'matrix_limit' using errcode='PT429',detail='3600';
  end if;

  select count(*) into retained_count from atum_private.company_project_sources s
    where s.company=p_company and s.project=p_project;
  if retained_count>100 then raise exception 'matrix_limit' using errcode='PT429',detail='3600'; end if;
  select coalesce(jsonb_agg(
    case when s.kind='channel' then jsonb_build_object(
      'id',s.id,'kind',s.kind,'state',s.state,'channelId',s.channel,
      'enrolledAt',s.enrolled_at,'withdrawnAt',s.withdrawn_at
    ) else jsonb_build_object(
      'id',s.id,'kind',s.kind,'state',s.state,'channelId',s.channel,
      'file',atum_private.company_drive_file_ref(f),
      'enrolledAt',s.enrolled_at,'withdrawnAt',s.withdrawn_at
    ) end order by s.enrolled_at,s.id
  ),'[]'::jsonb) into sources_value
    from atum_private.company_project_sources s
    left join atum_private.company_drive_files f on f.id=s.file
    where s.company=p_company and s.project=p_project;

  return jsonb_build_object(
    'schemaVersion',1,'companyId',p_company,'projectId',p_project,
    'authorityGeneration',(authority->>'authorityGeneration')::bigint,
    'sourceGeneration',source_generation,'eligibleChannels',eligible_channels,
    'eligibleFiles',eligible_files,'sources',sources_value,
    'coverage',jsonb_build_object('state',case when exists(
      select 1 from atum_private.company_project_sources s
      where s.company=p_company and s.project=p_project and s.state='active'
    ) then 'pending' else 'empty' end)
  );
end $$;

create function atum.company_project_sources_read(
  p_actor uuid,p_company uuid,p_project uuid
) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
  select atum_private.company_project_sources_document(p_actor,p_company,p_project)
$$;

create function atum.company_project_sources_command(
  p_actor uuid,p_company uuid,p_project uuid,p_input jsonb
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare request_id uuid; operation_name text; expected_generation bigint;
  current_generation bigint; next_generation bigint; input_keys text[];
  prior atum_private.company_project_source_requests;
  source_row atum_private.company_project_sources;
  channel_row atum_private.company_channels;
  file_row atum_private.company_drive_files;
  projection jsonb; source_id uuid;
begin
  perform atum_private.company_project_source_authority(p_actor,p_company,p_project,true);
  if p_input is null or jsonb_typeof(p_input)<>'object' or octet_length(p_input::text)>4096
    or jsonb_typeof(p_input->'requestId')<>'string'
    or coalesce(p_input->>'requestId','') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or jsonb_typeof(p_input->'operation')<>'string'
    or p_input->>'operation' not in ('include_channel','include_file','withdraw')
    or jsonb_typeof(p_input->'expectedSourceGeneration')<>'number'
    or coalesce(p_input->>'expectedSourceGeneration','') !~ '^(0|[1-9][0-9]{0,15})$'
    or (p_input->>'expectedSourceGeneration')::numeric>9007199254740991 then
    raise exception 'matrix_invalid';
  end if;
  request_id:=(p_input->>'requestId')::uuid;
  operation_name:=p_input->>'operation';
  expected_generation:=(p_input->>'expectedSourceGeneration')::bigint;
  input_keys:=(select array_agg(k order by k) from jsonb_object_keys(p_input) k);
  if operation_name='include_channel' then
    if input_keys is distinct from array['channelId','expectedSourceGeneration','operation','requestId']
      or jsonb_typeof(p_input->'channelId')<>'string'
      or coalesce(p_input->>'channelId','') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' then
      raise exception 'matrix_invalid';
    end if;
  elsif operation_name='include_file' then
    if input_keys is distinct from array['expectedSourceGeneration','fileId','operation','requestId','revision']
      or jsonb_typeof(p_input->'fileId')<>'string'
      or coalesce(p_input->>'fileId','') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
      or jsonb_typeof(p_input->'revision')<>'number' or p_input->>'revision'<>'1' then
      raise exception 'matrix_invalid';
    end if;
  else
    if input_keys is distinct from array['expectedSourceGeneration','operation','requestId','sourceId']
      or jsonb_typeof(p_input->'sourceId')<>'string'
      or coalesce(p_input->>'sourceId','') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' then
      raise exception 'matrix_invalid';
    end if;
  end if;

  perform pg_advisory_xact_lock(hashtextextended(
    'company-project-source-request:'||p_actor::text||':'||request_id::text,227));
  select * into prior from atum_private.company_project_source_requests
    where actor=p_actor and request=request_id;
  if found then
    if (prior.company,prior.project,prior.operation,prior.input)
      is distinct from (p_company,p_project,operation_name,p_input) then
      raise exception 'matrix_request_conflict' using errcode='PT409';
    end if;
    return atum_private.company_project_sources_document(p_actor,p_company,p_project);
  end if;

  perform pg_advisory_xact_lock(hashtextextended(
    'company-project-sources:'||p_company::text||':'||p_project::text,227));
  insert into atum_private.company_project_source_sets(company,project)
    values(p_company,p_project) on conflict do nothing;
  select generation into current_generation
    from atum_private.company_project_source_sets
    where company=p_company and project=p_project for update;
  if expected_generation<>current_generation then
    raise exception 'matrix_conflict' using errcode='PT409',detail='stale_generation';
  end if;
  if current_generation>=9007199254740991 then
    raise exception 'matrix_limit' using errcode='PT429',detail='86400';
  end if;
  next_generation:=current_generation+1;

  if operation_name in ('include_channel','include_file') and (
    select count(*) from atum_private.company_project_sources
    where company=p_company and project=p_project
  )>=100 then raise exception 'matrix_limit' using errcode='PT429',detail='86400'; end if;

  if operation_name='include_channel' then
    select * into channel_row from atum_private.company_channels
      where company=p_company and id=(p_input->>'channelId')::uuid
        and project=p_project and state='active' for share;
    if not found then raise exception 'matrix_denied'; end if;
    projection:=atum_private.company_channel_projection(p_actor,p_company,channel_row.id);
    if projection#>>'{room,state}'<>'ready' then raise exception 'matrix_denied'; end if;
    if exists(select 1 from atum_private.company_project_sources
      where company=p_company and project=p_project
        and (kind='channel' and channel=channel_row.id or state='active' and kind='channel')) then
      raise exception 'matrix_conflict' using errcode='PT409';
    end if;
    insert into atum_private.company_project_sources(
      company,project,kind,channel,enrolled_by,generation
    ) values(p_company,p_project,'channel',channel_row.id,p_actor,next_generation)
      returning id into source_id;
  elsif operation_name='include_file' then
    select f.* into file_row from atum_private.company_drive_files f
      join atum_private.company_channels c on c.company=f.company and c.id=f.channel
      where f.company=p_company and f.id=(p_input->>'fileId')::uuid
        and f.revision=(p_input->>'revision')::integer and f.state='published'
        and c.project=p_project and c.state='active' for share of f,c;
    if not found then raise exception 'matrix_denied'; end if;
    projection:=atum_private.company_channel_projection(p_actor,p_company,file_row.channel);
    if projection#>>'{room,state}'<>'ready' then raise exception 'matrix_denied'; end if;
    if exists(select 1 from atum_private.company_project_sources
      where company=p_company and project=p_project
        and (kind='company_file' and file=file_row.id and file_revision=file_row.revision
          or state='active' and kind='company_file')) then
      raise exception 'matrix_conflict' using errcode='PT409';
    end if;
    insert into atum_private.company_project_sources(
      company,project,kind,channel,file,file_revision,enrolled_by,generation
    ) values(p_company,p_project,'company_file',file_row.channel,file_row.id,
      file_row.revision,p_actor,next_generation) returning id into source_id;
  else
    select * into source_row from atum_private.company_project_sources
      where company=p_company and project=p_project
        and id=(p_input->>'sourceId')::uuid for update;
    if not found then raise exception 'matrix_denied'; end if;
    if source_row.state<>'active' then raise exception 'matrix_conflict' using errcode='PT409'; end if;
    update atum_private.company_project_sources
      set state='withdrawn',withdrawn_by=p_actor,withdrawn_at=clock_timestamp(),
        generation=next_generation
      where id=source_row.id;
    source_id:=source_row.id;
  end if;

  update atum_private.company_project_source_sets
    set generation=next_generation,updated_at=clock_timestamp()
    where company=p_company and project=p_project;
  insert into atum_private.company_project_source_requests(
    actor,request,company,project,operation,input,result_generation
  ) values(p_actor,request_id,p_company,p_project,operation_name,p_input,next_generation);
  return atum_private.company_project_sources_document(p_actor,p_company,p_project);
end $$;

revoke all on function atum_private.company_project_source_authority(uuid,uuid,uuid,boolean),
  atum_private.company_project_sources_document(uuid,uuid,uuid),
  atum.company_project_sources_read(uuid,uuid,uuid),
  atum.company_project_sources_command(uuid,uuid,uuid,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.company_project_sources_read(uuid,uuid,uuid),
  atum.company_project_sources_command(uuid,uuid,uuid,jsonb)
  to service_role;

commit;
