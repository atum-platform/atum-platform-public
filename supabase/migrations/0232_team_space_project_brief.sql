-- Team Space T3b3: deterministic cited brief and append-only correction.
-- No model, payer, second transcript, file-byte copy, deployment or activation.
begin;

create table atum_private.company_project_brief_sets (
  company uuid not null,
  project uuid not null,
  current_version bigint not null default 0
    check (current_version between 0 and 9007199254740991),
  current_base_version bigint not null default 0
    check (current_base_version between 0 and 9007199254740991),
  updated_at timestamptz not null default clock_timestamp(),
  primary key (company,project),
  foreign key (company,project)
    references atum_private.company_project_source_sets(company,project),
  check (current_base_version<=current_version),
  check ((current_version=0)=(current_base_version=0))
);

create table atum_private.company_project_brief_versions (
  company uuid not null,
  project uuid not null,
  version bigint not null check (version between 1 and 9007199254740991),
  base_version bigint not null check (base_version between 1 and 9007199254740991),
  kind text not null check (kind in ('base','correction')),
  reader uuid not null references atum_private.company_project_readers(executor),
  authority_generation bigint not null check (authority_generation between 1 and 9007199254740991),
  source_generation bigint not null check (source_generation between 1 and 9007199254740991),
  assignment_epoch bigint not null check (assignment_epoch between 1 and 9007199254740991),
  as_of timestamptz not null,
  input jsonb not null,
  created_at timestamptz not null default clock_timestamp(),
  primary key (company,project,version),
  foreign key (company,project)
    references atum_private.company_project_brief_sets(company,project),
  foreign key (company,project,base_version)
    references atum_private.company_project_brief_versions(company,project,version)
    deferrable initially deferred,
  check ((kind='base')=(base_version=version))
);
create index company_project_brief_versions_base_idx
  on atum_private.company_project_brief_versions(company,project,base_version,version);

create table atum_private.company_project_brief_items (
  company uuid not null,
  project uuid not null,
  base_version bigint not null,
  item_id text not null check (item_id ~ '^[a-f0-9]{64}$'),
  position integer not null check (position between 1 and 40),
  section text not null check (section in (
    'recent_update','decision','commitment','blocker','file_note'
  )),
  excerpt text not null check (char_length(excerpt) between 1 and 500),
  kind text not null check (kind in ('channel','company_file')),
  source uuid not null,
  channel uuid not null,
  event_id text check (event_id is null or (
    char_length(event_id) between 2 and 512 and event_id ~ '^\$[!-~]+$'
  )),
  revision_event_id text check (
    revision_event_id is null or (
      char_length(revision_event_id) between 2 and 512
      and revision_event_id ~ '^\$[!-~]+$'
    )
  ),
  file uuid references atum_private.company_drive_files(id),
  file_ref jsonb,
  cited_at timestamptz,
  citation jsonb not null,
  primary key (company,project,base_version,item_id),
  unique (company,project,base_version,position),
  foreign key (company,project,base_version)
    references atum_private.company_project_brief_versions(company,project,version),
  foreign key (company,project,source)
    references atum_private.company_project_sources(company,project,id),
  foreign key (company,channel) references atum_private.company_channels(company,id),
  check ((kind='channel' and event_id is not null and file is null and file_ref is null
      and cited_at is not null and section<>'file_note')
    or (kind='company_file' and event_id is null and revision_event_id is null
      and file is not null and file_ref is not null and section='file_note'))
);

create table atum_private.company_project_brief_corrections (
  correction_id uuid primary key default gen_random_uuid(),
  actor uuid not null references atum.principals(id),
  company uuid not null,
  project uuid not null,
  created_version bigint not null check (created_version between 1 and 9007199254740991),
  base_version bigint not null check (base_version between 1 and 9007199254740991),
  target_item_id text not null check (target_item_id ~ '^[a-f0-9]{64}$'),
  text text not null check (char_length(text) between 1 and 500),
  source_generation bigint not null check (source_generation between 1 and 9007199254740991),
  created_at timestamptz not null default clock_timestamp(),
  unique (company,project,created_version),
  foreign key (company,project,created_version)
    references atum_private.company_project_brief_versions(company,project,version),
  foreign key (company,project,base_version,target_item_id)
    references atum_private.company_project_brief_items(company,project,base_version,item_id)
);

create table atum_private.company_project_brief_requests (
  actor uuid not null references atum.principals(id),
  request uuid not null,
  company uuid not null,
  project uuid not null,
  input jsonb not null,
  result_version bigint not null check (result_version between 1 and 9007199254740991),
  created_at timestamptz not null default clock_timestamp(),
  primary key (actor,request),
  foreign key (company,project,result_version)
    references atum_private.company_project_brief_versions(company,project,version)
);

alter table atum_private.company_project_brief_sets enable row level security;
alter table atum_private.company_project_brief_versions enable row level security;
alter table atum_private.company_project_brief_items enable row level security;
alter table atum_private.company_project_brief_corrections enable row level security;
alter table atum_private.company_project_brief_requests enable row level security;
revoke all on atum_private.company_project_brief_sets,
  atum_private.company_project_brief_versions,
  atum_private.company_project_brief_items,
  atum_private.company_project_brief_corrections,
  atum_private.company_project_brief_requests
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum_private.company_project_brief_gap_valid(p_value jsonb)
returns boolean language sql immutable set search_path='' as $$
  select jsonb_typeof(p_value)='object'
    and (select array_agg(k order by k) from jsonb_object_keys(p_value) k)=array['code']
    and p_value->>'code' in ('assignment_unavailable','lease_contention',
      'reader_unavailable','roster_unresolved','backfill_pending',
      'history_gap','join_changed','file_unavailable','file_content_not_extractable','receipt_pending')
$$;

create function atum_private.company_project_brief_generation_valid(p_value jsonb)
returns boolean language plpgsql immutable set search_path='' as $$
begin
  if jsonb_typeof(p_value)<>'number' or p_value::text !~ '^[1-9][0-9]{0,15}$' then
    return false;
  end if;
  return p_value::numeric between 1 and 9007199254740991;
exception when others then return false;
end $$;

create function atum_private.company_project_brief_commit(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_project_readers; w atum_private.company_workspaces;
  ss atum_private.company_project_source_sets; s atum_private.company_project_sources;
  receipt atum_private.company_project_reader_receipts;
  set_row atum_private.company_project_brief_sets;
  prior atum_private.company_project_brief_versions;
  observation jsonb; item jsonb; citation jsonb; gap jsonb;
  holder uuid; token text; epoch bigint; observed timestamptz; cited timestamptz;
  keys text[]; observation_keys text[]; item_keys text[]; citation_keys text[];
  active_count integer; observation_count integer; item_count integer; gap_count integer;
  next_version bigint; base_version bigint; position_value integer:=0;
  source_id uuid; channel_id uuid; item_id text; section_name text; kind_name text;
  file_row atum_private.company_drive_files; replay boolean:=false;
  publication_actor uuid; publication jsonb;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or octet_length(p_input::text)>65536 then raise exception 'matrix_invalid'; end if;
  select array_agg(k order by k) into keys from jsonb_object_keys(p_input) k;
  if keys is distinct from array['assignmentEpoch','authorityGeneration','companyId','gaps','holderId',
      'items','leaseToken','observations','observedAt','operation','projectId','schemaVersion','sourceGeneration']
    or p_input->>'schemaVersion'<>'3' or p_input->>'operation'<>'commit_brief'
    or coalesce(p_input->>'companyId','') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or coalesce(p_input->>'projectId','') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or coalesce(p_input->>'holderId','') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or char_length(coalesce(p_input->>'leaseToken','')) not between 32 and 512
    or coalesce(p_input->>'leaseToken','') !~ '^[A-Za-z0-9_-]+$'
    or not atum_private.company_project_brief_generation_valid(p_input->'authorityGeneration')
    or not atum_private.company_project_brief_generation_valid(p_input->'sourceGeneration')
    or not atum_private.company_project_brief_generation_valid(p_input->'assignmentEpoch')
    or jsonb_typeof(p_input->'observations')<>'array'
    or jsonb_typeof(p_input->'items')<>'array'
    or jsonb_typeof(p_input->'gaps')<>'array'
    or jsonb_typeof(p_input->'observedAt')<>'string' then raise exception 'matrix_invalid'; end if;
  holder:=(p_input->>'holderId')::uuid; token:=p_input->>'leaseToken';
  epoch:=(p_input->>'assignmentEpoch')::bigint;
  r:=atum_private.company_project_reader_assert_term(
    p_controller,p_credential_digest,p_executor,holder,token,epoch);
  if (r.company,r.project) is distinct from
      ((p_input->>'companyId')::uuid,(p_input->>'projectId')::uuid)
    or r.trust<>'active' or r.session_state<>'active'
    or r.session_expires<=clock_timestamp()
    or not exists(select 1 from atum_private.company_project_reader_custody c
      where c.reader=r.executor and c.assignment_epoch=r.assignment_epoch) then
    raise exception 'matrix_denied';
  end if;
  select * into w from atum_private.company_workspaces where principal=r.company for share;
  select * into ss from atum_private.company_project_source_sets
    where company=r.company and project=r.project for share;
  if w.principal is null or ss.company is null
    or w.generation<>(p_input->>'authorityGeneration')::bigint
    or ss.generation<>(p_input->>'sourceGeneration')::bigint
    or r.assignment_epoch<>epoch then raise exception 'matrix_denied'; end if;
  begin observed:=(p_input->>'observedAt')::timestamptz;
  exception when others then raise exception 'matrix_invalid'; end;
  if observed<'2020-01-01'::timestamptz or observed>clock_timestamp()+interval '5 minutes' then
    raise exception 'matrix_denied';
  end if;
  active_count:=(select count(*) from atum_private.company_project_sources x
    where x.company=r.company and x.project=r.project and x.state='active');
  observation_count:=jsonb_array_length(p_input->'observations');
  item_count:=jsonb_array_length(p_input->'items');
  gap_count:=jsonb_array_length(p_input->'gaps');
  if active_count<1 or active_count>2 or observation_count<>active_count
    or item_count>40 or gap_count>10 then raise exception 'matrix_invalid'; end if;
  if (select count(distinct value->>'sourceId') from jsonb_array_elements(p_input->'observations'))<>observation_count
    or (select count(distinct value->>'itemId') from jsonb_array_elements(p_input->'items'))<>item_count
    or (select count(distinct value::text) from jsonb_array_elements(p_input->'gaps'))<>gap_count
    or (select count(*) from jsonb_array_elements(p_input->'items') x where x->>'section'='recent_update')>10
    or (select count(*) from jsonb_array_elements(p_input->'items') x where x->>'section'='decision')>10
    or (select count(*) from jsonb_array_elements(p_input->'items') x where x->>'section'='commitment')>10
    or (select count(*) from jsonb_array_elements(p_input->'items') x where x->>'section'='blocker')>9
    or (select count(*) from jsonb_array_elements(p_input->'items') x where x->>'section'='file_note')>1 then
    raise exception 'matrix_invalid';
  end if;
  for gap in select value from jsonb_array_elements(p_input->'gaps') loop
    if not atum_private.company_project_brief_gap_valid(gap) then raise exception 'matrix_invalid'; end if;
  end loop;
  for observation in select value from jsonb_array_elements(p_input->'observations') loop
    if jsonb_typeof(observation)<>'object'
      or coalesce(observation->>'sourceId','') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
      or jsonb_typeof(observation->'observedAt')<>'string' then raise exception 'matrix_invalid'; end if;
    source_id:=(observation->>'sourceId')::uuid; kind_name:=observation->>'kind';
    begin cited:=(observation->>'observedAt')::timestamptz;
    exception when others then raise exception 'matrix_invalid'; end;
    select * into s from atum_private.company_project_sources
      where company=r.company and project=r.project and id=source_id and state='active' for share;
    select * into receipt from atum_private.company_project_reader_receipts
      where company=r.company and project=r.project and source=source_id for share;
    if s.id is null or receipt.source is null or receipt.state<>'live'
      or not atum_private.company_project_reader_receipt_current(
        r.executor,s.id,w.generation,ss.generation,r.assignment_epoch)
      or cited is distinct from receipt.observed_at then raise exception 'matrix_denied'; end if;
    select array_agg(k order by k) into observation_keys from jsonb_object_keys(observation) k;
    if kind_name='channel' then
      if s.kind<>'channel'
        or observation_keys is distinct from array['kind','observedAt','policyWitness','roomId','sourceId','throughEventId']
        or coalesce(observation->>'roomId','') !~ '^![!-9;-~]{1,255}:[!-~]{1,255}$'
        or char_length(coalesce(observation->>'throughEventId','')) not between 2 and 512
        or coalesce(observation->>'throughEventId','') !~ '^\$[!-~]+$'
        or coalesce(observation->>'policyWitness','') !~ '^[a-f0-9]{64}$'
        or observation->>'roomId' is distinct from receipt.room
        or observation->>'throughEventId' is distinct from receipt.through_event
        or observation->>'policyWitness' is distinct from receipt.policy_witness then
        raise exception 'matrix_denied';
      end if;
    elsif kind_name='company_file' then
      if s.kind<>'company_file'
        or observation_keys is distinct from array['file','kind','observedAt','sourceId']
        or jsonb_typeof(observation->'file')<>'object' then raise exception 'matrix_invalid'; end if;
      select * into file_row from atum_private.company_drive_files
        where company=r.company and id=s.file for share;
      if file_row.id is null or file_row.state<>'published' or file_row.revision<>1
        or observation->'file'<>atum_private.company_drive_file_ref(file_row)
        or receipt.file<>file_row.id or receipt.file_sha256<>file_row.sha256
        or receipt.file_size<>file_row.byte_size then raise exception 'matrix_denied'; end if;
    else raise exception 'matrix_invalid'; end if;
  end loop;
  if observed is distinct from (select max((value->>'observedAt')::timestamptz)
      from jsonb_array_elements(p_input->'observations')) then raise exception 'matrix_invalid'; end if;
  for item in select value from jsonb_array_elements(p_input->'items') loop
    if jsonb_typeof(item)<>'object' then raise exception 'matrix_invalid'; end if;
    select array_agg(k order by k) into item_keys from jsonb_object_keys(item) k;
    if item_keys is distinct from array['citation','excerpt','itemId','section']
      or coalesce(item->>'itemId','') !~ '^[a-f0-9]{64}$'
      or item->>'section' not in ('recent_update','decision','commitment','blocker','file_note')
      or jsonb_typeof(item->'excerpt')<>'string'
      or char_length(item->>'excerpt') not between 1 and 500
      or jsonb_typeof(item->'citation')<>'object' then raise exception 'matrix_invalid'; end if;
    item_id:=item->>'itemId'; section_name:=item->>'section'; citation:=item->'citation';
    select array_agg(k order by k) into citation_keys from jsonb_object_keys(citation) k;
    if coalesce(citation->>'sourceId','') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
      or coalesce(citation->>'channelId','') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' then
      raise exception 'matrix_invalid';
    end if;
    source_id:=(citation->>'sourceId')::uuid; channel_id:=(citation->>'channelId')::uuid;
    select * into s from atum_private.company_project_sources
      where company=r.company and project=r.project and id=source_id and state='active' for share;
    if s.id is null or s.channel<>channel_id then raise exception 'matrix_denied'; end if;
    if citation->>'kind'='channel' then
      if s.kind<>'channel' or section_name='file_note'
        or citation_keys not in (array['at','channelId','eventId','kind','sourceId'],
          array['at','channelId','eventId','kind','revisionEventId','sourceId'])
        or char_length(coalesce(citation->>'eventId','')) not between 2 and 512
        or coalesce(citation->>'eventId','') !~ '^\$[!-~]+$'
        or (citation ? 'revisionEventId' and (
          char_length(coalesce(citation->>'revisionEventId','')) not between 2 and 512
          or coalesce(citation->>'revisionEventId','') !~ '^\$[!-~]+$'
        ))
        or jsonb_typeof(citation->'at')<>'string' then raise exception 'matrix_invalid'; end if;
      begin cited:=(citation->>'at')::timestamptz;
      exception when others then raise exception 'matrix_invalid'; end;
      if cited<'2020-01-01'::timestamptz or cited>(select (o->>'observedAt')::timestamptz
          from jsonb_array_elements(p_input->'observations') o
          where o->>'sourceId'=citation->>'sourceId') then raise exception 'matrix_denied'; end if;
    elsif citation->>'kind'='company_file' then
      if s.kind<>'company_file' or section_name<>'file_note'
        or citation_keys is distinct from array['channelId','file','kind','sourceId']
        or jsonb_typeof(citation->'file')<>'object' then raise exception 'matrix_invalid'; end if;
      select * into file_row from atum_private.company_drive_files
        where company=r.company and id=s.file for share;
      if file_row.id is null or citation->'file'<>atum_private.company_drive_file_ref(file_row) then
        raise exception 'matrix_denied';
      end if;
    else raise exception 'matrix_invalid'; end if;
  end loop;
  insert into atum_private.company_project_brief_sets(company,project)
    values(r.company,r.project) on conflict do nothing;
  select * into set_row from atum_private.company_project_brief_sets
    where company=r.company and project=r.project for update;
  if set_row.current_base_version>0 then
    select * into prior from atum_private.company_project_brief_versions
      where company=r.company and project=r.project and version=set_row.current_base_version;
    replay:=prior.kind='base' and prior.authority_generation=w.generation
      and prior.source_generation=ss.generation and prior.assignment_epoch=r.assignment_epoch
      and prior.input=p_input;
    if not replay and prior.kind='base' and prior.authority_generation=w.generation
      and prior.source_generation=ss.generation and prior.assignment_epoch=r.assignment_epoch
      and prior.input->'observations'=p_input->'observations' then
      raise exception 'matrix_request_conflict' using errcode='PT409';
    end if;
  end if;
  if replay then
    return jsonb_build_object('schemaVersion',3,'accepted',true,
      'briefVersion',set_row.current_version,'baseVersion',set_row.current_base_version,
      'sourceGeneration',ss.generation,'asOf',prior.as_of);
  end if;
  next_version:=set_row.current_version+1; base_version:=next_version;
  insert into atum_private.company_project_brief_versions(
    company,project,version,base_version,kind,reader,authority_generation,
    source_generation,assignment_epoch,as_of,input
  ) values(r.company,r.project,next_version,base_version,'base',r.executor,
    w.generation,ss.generation,r.assignment_epoch,observed,p_input);
  position_value:=0;
  for item in select value from jsonb_array_elements(p_input->'items') loop
    position_value:=position_value+1; citation:=item->'citation'; kind_name:=citation->>'kind';
    source_id:=(citation->>'sourceId')::uuid; channel_id:=(citation->>'channelId')::uuid;
    select * into s from atum_private.company_project_sources
      where company=r.company and project=r.project and id=source_id;
    insert into atum_private.company_project_brief_items(
      company,project,base_version,item_id,position,section,excerpt,kind,source,channel,
      event_id,revision_event_id,file,file_ref,cited_at,citation
    ) values(r.company,r.project,base_version,item->>'itemId',position_value,item->>'section',
      item->>'excerpt',kind_name,source_id,channel_id,
      case when kind_name='channel' then citation->>'eventId' end,
      case when kind_name='channel' then citation->>'revisionEventId' end,
      case when kind_name='company_file' then s.file end,
      case when kind_name='company_file' then citation->'file' end,
      case when kind_name='channel' then (citation->>'at')::timestamptz end,citation);
  end loop;
  update atum_private.company_project_brief_sets set current_version=next_version,
    current_base_version=base_version,updated_at=clock_timestamp()
    where company=r.company and project=r.project;
  select pm.member into publication_actor from atum_private.company_project_members pm
    join atum_private.company_memberships cm on cm.company=pm.company and cm.member=pm.member
    join atum.principals h on h.id=pm.member
    where pm.company=r.company and pm.project=r.project
      and cm.state='active' and h.kind='human' and h.state='active'
    order by pm.member limit 1;
  if publication_actor is null then raise exception 'matrix_denied'; end if;
  publication:=atum_private.company_project_brief_document(publication_actor,r.company,r.project);
  if publication->>'coverage'<>'live' or octet_length(publication::text)>32768 then
    raise exception 'matrix_limit' using errcode='PT429'; end if;
  return jsonb_build_object('schemaVersion',3,'accepted',true,
    'briefVersion',next_version,'baseVersion',base_version,
    'sourceGeneration',ss.generation,'asOf',observed);
end $$;

create function atum.company_project_brief_commit(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb
) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
  select atum_private.company_project_brief_commit(
    p_controller,p_credential_digest,p_executor,p_input)
$$;

create function atum_private.company_project_brief_document(
  p_actor uuid,p_company uuid,p_project uuid
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare authority jsonb; status jsonb; set_row atum_private.company_project_brief_sets;
  base atum_private.company_project_brief_versions; project_row atum_private.company_projects;
  authority_generation bigint; source_generation bigint; owner_count integer;
  coverage text; sections jsonb; corrections jsonb; gaps jsonb; observations_current boolean;
begin
  authority:=atum_private.company_project_source_authority(p_actor,p_company,p_project,false);
  authority_generation:=(authority->>'authorityGeneration')::bigint;
  status:=atum_private.company_project_reader_status_document(p_actor,p_company,p_project);
  source_generation:=(status->>'sourceGeneration')::bigint;
  select * into project_row from atum_private.company_projects
    where company=p_company and id=p_project for share;
  select count(*) into owner_count from atum_private.company_project_members pm
    join atum_private.company_memberships cm on cm.company=pm.company and cm.member=pm.member
    join atum.principals h on h.id=pm.member
    where pm.company=p_company and pm.project=p_project
      and cm.state='active' and h.kind='human' and h.state='active';
  select * into set_row from atum_private.company_project_brief_sets
    where company=p_company and project=p_project;
  coverage:=status#>>'{coverage,state}';
  if coverage='empty' then
    return jsonb_build_object('schemaVersion',3,'companyId',p_company,'projectId',p_project,
      'authorityGeneration',authority_generation,'sourceGeneration',source_generation,
      'coverage','empty','goal',jsonb_build_object('displayName',project_row.display_name),
      'owners',jsonb_build_object('activeCount',owner_count),'gaps','[]'::jsonb);
  end if;
  if set_row.current_base_version>0 then
    select * into base from atum_private.company_project_brief_versions
      where company=p_company and project=p_project and version=set_row.current_base_version;
  end if;
  observations_current:=base.version is not null and coverage='live'
    and base.authority_generation=authority_generation
    and base.source_generation=source_generation
    and exists(select 1 from atum_private.company_project_readers r
      where r.company=p_company and r.project=p_project
        and r.assignment_epoch=base.assignment_epoch and r.executor=base.reader)
    and not exists(
      select 1 from atum_private.company_project_sources s
      left join atum_private.company_project_reader_receipts x
        on x.company=s.company and x.project=s.project and x.source=s.id
      where s.company=p_company and s.project=p_project and s.state='active'
        and not exists(select 1 from jsonb_array_elements(base.input->'observations') o
          where (o->>'sourceId')::uuid=s.id
            and ((s.kind='channel' and o->>'kind'='channel'
              and o->>'roomId'=x.room and o->>'throughEventId'=x.through_event
              and o->>'policyWitness'=x.policy_witness
              and (o->>'observedAt')::timestamptz=x.observed_at)
            or (s.kind='company_file' and o->>'kind'='company_file'
              and (o->>'observedAt')::timestamptz=x.observed_at
              and o->'file'=atum_private.company_drive_file_ref(
                (select f from atum_private.company_drive_files f where f.id=s.file))))));
  if not observations_current then
    coverage:=case when coverage in ('paused','attention') then coverage
      when base.version is null then 'pending' else 'stale' end;
    gaps:=case when status#>'{coverage,gapCode}' is null then '[]'::jsonb
      else jsonb_build_array(jsonb_build_object('code',status#>>'{coverage,gapCode}')) end;
    return jsonb_build_object('schemaVersion',3,'companyId',p_company,'projectId',p_project,
      'authorityGeneration',authority_generation,'sourceGeneration',source_generation,
      'coverage',coverage,'goal',jsonb_build_object('displayName',project_row.display_name),
      'owners',jsonb_build_object('activeCount',owner_count),'gaps',gaps);
  end if;
  select jsonb_build_object(
    'recentUpdates',coalesce(jsonb_agg(jsonb_build_object(
      'itemId',i.item_id,'section',i.section,'excerpt',i.excerpt,'citation',i.citation)
      order by i.position) filter(where i.section='recent_update'),'[]'::jsonb),
    'decisions',coalesce(jsonb_agg(jsonb_build_object(
      'itemId',i.item_id,'section',i.section,'excerpt',i.excerpt,'citation',i.citation)
      order by i.position) filter(where i.section='decision'),'[]'::jsonb),
    'commitments',coalesce(jsonb_agg(jsonb_build_object(
      'itemId',i.item_id,'section',i.section,'excerpt',i.excerpt,'citation',i.citation)
      order by i.position) filter(where i.section='commitment'),'[]'::jsonb),
    'blockers',coalesce(jsonb_agg(jsonb_build_object(
      'itemId',i.item_id,'section',i.section,'excerpt',i.excerpt,'citation',i.citation)
      order by i.position) filter(where i.section='blocker'),'[]'::jsonb),
    'fileNotes',coalesce(jsonb_agg(jsonb_build_object(
      'itemId',i.item_id,'section',i.section,'excerpt',i.excerpt,'citation',i.citation)
      order by i.position) filter(where i.section='file_note'),'[]'::jsonb)
  ) into sections from atum_private.company_project_brief_items i
    where i.company=p_company and i.project=p_project and i.base_version=base.version;
  select coalesce(jsonb_agg(jsonb_build_object(
    'correctionId',c.correction_id,'createdVersion',c.created_version,
    'targetItemId',c.target_item_id,'text',c.text,'createdAt',c.created_at,
    'carried',c.base_version<>base.version,'authoredByMe',c.actor=p_actor
  ) order by c.created_version),'[]'::jsonb) into corrections
    from atum_private.company_project_brief_corrections c
    where c.company=p_company and c.project=p_project
      and exists(select 1 from atum_private.company_project_brief_items i
        where i.company=p_company and i.project=p_project and i.base_version=base.version
          and i.item_id=c.target_item_id);
  gaps:=coalesce(base.input->'gaps','[]'::jsonb);
  return jsonb_build_object('schemaVersion',3,'companyId',p_company,'projectId',p_project,
    'authorityGeneration',authority_generation,'sourceGeneration',source_generation,
    'briefVersion',set_row.current_version,'asOf',base.as_of,'coverage','live',
    'goal',jsonb_build_object('displayName',project_row.display_name),
    'owners',jsonb_build_object('activeCount',owner_count),'sections',sections,
    'corrections',corrections,'gaps',gaps);
end $$;

create function atum.company_project_brief_read(
  p_actor uuid,p_company uuid,p_project uuid
) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
  select atum_private.company_project_brief_document(p_actor,p_company,p_project)
$$;

create function atum.company_project_brief_correct(
  p_actor uuid,p_company uuid,p_project uuid,p_input jsonb
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare authority jsonb; ss atum_private.company_project_source_sets;
  set_row atum_private.company_project_brief_sets; base atum_private.company_project_brief_versions;
  prior atum_private.company_project_brief_requests; keys text[]; request_id uuid;
  target_id text; next_version bigint; expected_version bigint; expected_source bigint;
  correction_text text; correction_id uuid; current_doc jsonb;
begin
  authority:=atum_private.company_project_source_authority(p_actor,p_company,p_project,false);
  if p_input is null or jsonb_typeof(p_input)<>'object' or octet_length(p_input::text)>4096 then
    raise exception 'matrix_invalid'; end if;
  select array_agg(k order by k) into keys from jsonb_object_keys(p_input) k;
  if keys is distinct from array['expectedBriefVersion','expectedSourceGeneration','requestId','targetItemId','text']
    or coalesce(p_input->>'requestId','') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or coalesce(p_input->>'targetItemId','') !~ '^[a-f0-9]{64}$'
    or not atum_private.company_project_brief_generation_valid(p_input->'expectedBriefVersion')
    or not atum_private.company_project_brief_generation_valid(p_input->'expectedSourceGeneration')
    or jsonb_typeof(p_input->'text')<>'string'
    or char_length(p_input->>'text') not between 1 and 500 then raise exception 'matrix_invalid'; end if;
  request_id:=(p_input->>'requestId')::uuid; target_id:=p_input->>'targetItemId';
  expected_version:=(p_input->>'expectedBriefVersion')::bigint;
  expected_source:=(p_input->>'expectedSourceGeneration')::bigint;
  correction_text:=p_input->>'text';
  select * into prior from atum_private.company_project_brief_requests
    where actor=p_actor and request=request_id;
  if found then
    if prior.company<>p_company or prior.project<>p_project or prior.input<>p_input then
      raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
    return atum_private.company_project_brief_document(p_actor,p_company,p_project);
  end if;
  select * into ss from atum_private.company_project_source_sets
    where company=p_company and project=p_project for share;
  select * into set_row from atum_private.company_project_brief_sets
    where company=p_company and project=p_project for update;
  current_doc:=atum_private.company_project_brief_document(p_actor,p_company,p_project);
  if ss.company is null or set_row.company is null or current_doc->>'coverage'<>'live'
    or ss.generation<>expected_source or set_row.current_version<>expected_version then
    raise exception 'matrix_conflict' using errcode='PT409'; end if;
  select * into base from atum_private.company_project_brief_versions
    where company=p_company and project=p_project and version=set_row.current_base_version;
  if not exists(select 1 from atum_private.company_project_brief_items i
      where i.company=p_company and i.project=p_project and i.base_version=base.version
        and i.item_id=target_id) then raise exception 'matrix_not_found' using errcode='PT404'; end if;
  if (select count(*) from atum_private.company_project_brief_corrections c
      where c.company=p_company and c.project=p_project)>=100 then
    raise exception 'matrix_limit' using errcode='PT429'; end if;
  next_version:=set_row.current_version+1; correction_id:=gen_random_uuid();
  insert into atum_private.company_project_brief_versions(
    company,project,version,base_version,kind,reader,authority_generation,
    source_generation,assignment_epoch,as_of,input
  ) values(p_company,p_project,next_version,base.version,'correction',base.reader,
    base.authority_generation,base.source_generation,base.assignment_epoch,base.as_of,p_input);
  insert into atum_private.company_project_brief_corrections(
    correction_id,actor,company,project,created_version,base_version,target_item_id,
    text,source_generation
  ) values(correction_id,p_actor,p_company,p_project,next_version,base.version,target_id,
    correction_text,ss.generation);
  insert into atum_private.company_project_brief_requests(
    actor,request,company,project,input,result_version
  ) values(p_actor,request_id,p_company,p_project,p_input,next_version);
  update atum_private.company_project_brief_sets set current_version=next_version,
    updated_at=clock_timestamp() where company=p_company and project=p_project;
  current_doc:=atum_private.company_project_brief_document(p_actor,p_company,p_project);
  if octet_length(current_doc::text)>32768 then
    raise exception 'matrix_limit' using errcode='PT429'; end if;
  return current_doc;
end $$;

revoke all on function atum_private.company_project_brief_gap_valid(jsonb),
  atum_private.company_project_brief_generation_valid(jsonb),
  atum_private.company_project_brief_commit(uuid,text,uuid,jsonb),
  atum.company_project_brief_commit(uuid,text,uuid,jsonb),
  atum_private.company_project_brief_document(uuid,uuid,uuid),
  atum.company_project_brief_read(uuid,uuid,uuid),
  atum.company_project_brief_correct(uuid,uuid,uuid,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.company_project_brief_commit(uuid,text,uuid,jsonb),
  atum.company_project_brief_read(uuid,uuid,uuid),
  atum.company_project_brief_correct(uuid,uuid,uuid,jsonb)
  to service_role;

commit;
