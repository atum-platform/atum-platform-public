-- 0325: board-derived company project brain v4.
begin;
set local lock_timeout='10s';

do $guard$ begin
  if to_regclass('atum_private.company_project_summary_sets_v4') is not null
    or to_regprocedure('atum.company_project_brain_read_v4(uuid,uuid,uuid)') is not null
  then raise exception '0325 apply refused: already applied or partial 0325 state'; end if;
  if to_regclass('atum_private.company_boards') is null
    or to_regprocedure('atum.company_project_reader_work_v4(uuid,text,uuid,uuid)') is null
    or to_regprocedure('atum_private.company_project_source_current(uuid)') is null
  then raise exception '0325 refused: apply 0320 and 0324 first'; end if;
end $guard$;

create table atum_private.company_project_summary_sets_v4(
  company uuid not null,
  project uuid not null,
  projection_revision bigint not null default 1 check(projection_revision between 1 and 9007199254740991),
  current_version bigint not null default 0 check(current_version between 0 and 9007199254740991),
  updated_at timestamptz not null default clock_timestamp(),
  primary key(company,project),
  foreign key(company,project) references atum_private.company_projects(company,id) on delete cascade
);

create table atum_private.company_project_summary_versions_v4(
  company uuid not null,
  project uuid not null,
  version bigint not null check(version between 1 and 9007199254740991),
  reader uuid not null references atum_private.company_project_readers(executor),
  authority_generation bigint not null check(authority_generation between 1 and 9007199254740991),
  source_generation bigint not null check(source_generation between 1 and 9007199254740991),
  publication_generation bigint not null check(publication_generation between 1 and 9007199254740991),
  board_revision bigint not null check(board_revision between 1 and 9007199254740991),
  projection_revision bigint not null check(projection_revision between 1 and 9007199254740991),
  assignment_epoch bigint not null check(assignment_epoch between 1 and 9007199254740991),
  card_revision_digest text not null check(card_revision_digest~'^[a-f0-9]{64}$'),
  evidence_digest text not null check(evidence_digest~'^[a-f0-9]{64}$'),
  as_of timestamptz not null,
  input jsonb not null,
  created_at timestamptz not null default clock_timestamp(),
  primary key(company,project,version),
  foreign key(company,project) references atum_private.company_project_summary_sets_v4(company,project)
);

create table atum_private.company_project_summary_corrections_v4(
  id uuid primary key default gen_random_uuid(),
  actor uuid not null references atum.principals(id),
  company uuid not null,
  project uuid not null,
  created_version bigint not null check(created_version between 1 and 9007199254740991),
  target_kind text not null check(target_kind in ('decision','open_question')),
  target_item text not null check(target_item~'^[a-f0-9]{64}$'),
  text text not null check(char_length(text) between 1 and 500),
  created_at timestamptz not null default clock_timestamp(),
  foreign key(company,project,created_version)
    references atum_private.company_project_summary_versions_v4(company,project,version)
);
create index company_project_summary_corrections_v4_project_idx
  on atum_private.company_project_summary_corrections_v4(company,project,created_at,id);

create table atum_private.company_project_summary_requests_v4(
  actor uuid not null references atum.principals(id),
  request uuid not null,
  company uuid not null,
  project uuid not null,
  input jsonb not null,
  created_at timestamptz not null default clock_timestamp(),
  primary key(actor,request),
  unique(request),
  foreign key(company,project) references atum_private.company_project_summary_sets_v4(company,project)
);

alter table atum_private.company_project_summary_sets_v4 enable row level security;
alter table atum_private.company_project_summary_versions_v4 enable row level security;
alter table atum_private.company_project_summary_corrections_v4 enable row level security;
alter table atum_private.company_project_summary_requests_v4 enable row level security;
revoke all on atum_private.company_project_summary_sets_v4,
  atum_private.company_project_summary_versions_v4,
  atum_private.company_project_summary_corrections_v4,
  atum_private.company_project_summary_requests_v4
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum_private.company_project_summary_set_ensure() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  insert into atum_private.company_project_summary_sets_v4(company,project)
    values(new.company,new.id) on conflict(company,project) do nothing;
  return new;
end $$;
create trigger company_project_summary_project_insert
after insert on atum_private.company_projects for each row
execute function atum_private.company_project_summary_set_ensure();
insert into atum_private.company_project_summary_sets_v4(company,project)
select company,id from atum_private.company_projects on conflict(company,project) do nothing;

create function atum_private.company_project_summary_board_changed() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if tg_op='INSERT' then
    if new.project is not null then
      update atum_private.company_project_summary_sets_v4 set projection_revision=projection_revision+1,
        updated_at=clock_timestamp() where company=new.company and project=new.project;
    end if;
  else
    if old.project is not null then
      update atum_private.company_project_summary_sets_v4 set projection_revision=projection_revision+1,
        updated_at=clock_timestamp() where company=old.company and project=old.project;
    end if;
    if new.project is not null and new.project is distinct from old.project then
      update atum_private.company_project_summary_sets_v4 set projection_revision=projection_revision+1,
        updated_at=clock_timestamp() where company=new.company and project=new.project;
    end if;
  end if;
  return new;
end $$;
create trigger company_project_summary_board_change
after insert or update of title,status,due,project,publication_kind,publication_channel,source_valid,archived
on atum_private.company_board_cards for each row
execute function atum_private.company_project_summary_board_changed();

create function atum_private.company_project_board_card_publishable(
  c atum_private.company_board_cards,p_project uuid
) returns boolean language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select c.project=p_project and c.source_valid and not c.archived
    and (c.publication_kind='company' or atum_private.company_project_channel_publishable(
      c.company,p_project,c.publication_channel))
$$;

create function atum_private.company_project_task_ref_v4(c atum_private.company_board_cards)
returns jsonb language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('cardId',c.id,'cardRevision',c.revision,'title',c.title,
    'status',c.status,'accepted',c.status<>'suggested','primaryOwner',(
      select mr.member_ref from atum_private.company_board_card_members cm
      join atum_private.company_memberships m
        on m.company=cm.company and m.member=cm.member and m.state='active'
      join atum_private.company_member_refs mr on mr.company=cm.company and mr.member=cm.member
      where cm.company=c.company and cm.card=c.id and cm.relation='owner' and cm.primary_owner
        and (c.publication_channel is null
          or atum_private.company_channel_audience(cm.member,c.company,c.publication_channel))
      limit 1),'due',c.due,'sourceThreadEventId',case when c.publication_kind='channel'
        then c.conversation_thread end)
$$;

create function atum_private.company_project_board_snapshot_v4(
  p_company uuid,p_project uuid
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_accepted jsonb;v_suggested jsonb;v_digest text;v_overdue bigint;
  b atum_private.company_boards;s atum_private.company_project_summary_sets_v4;
begin
  select * into b from atum_private.company_boards where company=p_company;
  select * into s from atum_private.company_project_summary_sets_v4
    where company=p_company and project=p_project;
  if b.company is null or s.company is null then raise exception 'matrix_denied'; end if;
  select coalesce(jsonb_agg(atum_private.company_project_task_ref_v4(c) order by c.id)
      filter(where c.status<>'suggested'),'[]'::jsonb),
    coalesce(jsonb_agg(atum_private.company_project_task_ref_v4(c) order by c.id)
      filter(where c.status='suggested'),'[]'::jsonb),
    count(*) filter(where c.status not in ('suggested','done') and c.due_at<clock_timestamp())
    into v_accepted,v_suggested,v_overdue
    from atum_private.company_board_cards c
    where c.company=p_company and atum_private.company_project_board_card_publishable(c,p_project);
  if jsonb_array_length(v_accepted)>100 or jsonb_array_length(v_suggested)>40 then
    raise exception 'matrix_limit' using errcode='PT429'; end if;
  v_digest:=encode(extensions.digest(convert_to(jsonb_build_object(
    'accepted',v_accepted,'suggested',v_suggested)::text,'UTF8'),'sha256'),'hex');
  return jsonb_build_object('boardRevision',b.revision,'projectionRevision',s.projection_revision,
    'boardAsOf',to_char(b.updated_at at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
    'cardRevisionDigest',v_digest,'acceptedTasks',v_accepted,'suggestedTasks',v_suggested,
    'overdueAcceptedCount',v_overdue);
end $$;

create function atum_private.company_project_summary_evidence_valid_v4(
  p_company uuid,p_project uuid,p_items jsonb,p_allowed_sections text[]
) returns boolean
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare v_item jsonb;v_citation jsonb;s atum_private.company_project_sources;
begin
  if jsonb_typeof(p_items)<>'array' then return false; end if;
  for v_item in select value from jsonb_array_elements(p_items) loop
    if jsonb_typeof(v_item)<>'object' or v_item->>'itemId'!~'^[a-f0-9]{64}$'
      or char_length(v_item->>'excerpt') not between 1 and 500
      or v_item->>'assertion' not in ('source','correction')
      or jsonb_typeof(v_item->'citation')<>'object' then return false; end if;
    v_citation:=v_item->'citation';
    select * into s from atum_private.company_project_sources
      where company=p_company and project=p_project and id=(v_citation->>'sourceId')::uuid;
    if not found or not atum_private.company_project_source_current(s.id)
      or v_citation->>'channelId'<>s.channel::text then return false; end if;
    if v_citation->>'kind'='channel' then
      if s.kind<>'channel' or v_citation->>'eventId'!~'^\$[!-~]+' then return false; end if;
    elsif v_citation->>'kind'='company_file' then
      if s.kind<>'company_file' or v_citation->'file' is distinct from
        atum_private.company_project_source_ref_v4(s)->'file' then return false; end if;
    else return false; end if;
  end loop;
  return true;
exception when others then return false;
end $$;

create function atum.company_project_summary_commit_v4(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_project_readers;w atum_private.company_workspaces;
  ss atum_private.company_project_source_sets;ps atum_private.company_project_summary_sets_v4;
  v_snapshot jsonb;v_publication bigint;v_evidence text;v_version bigint;
  v_observed timestamptz;v_prior atum_private.company_project_summary_versions_v4;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or octet_length(p_input::text)>131072
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k) is distinct from
      array['acceptedTasks','assignmentEpoch','authorityGeneration','boardRevision','cardRevisionDigest',
        'companyId','decisions','evidenceDigest','fileNotes','gaps','goal','holderId','leaseToken','observedAt',
        'openQuestions','operation','projectId','projectionRevision','publicationGeneration','schemaVersion',
        'sourceGeneration','suggestedTasks']
    or p_input->>'schemaVersion'<>'4' or p_input->>'operation'<>'commit_summary'
    then raise exception 'matrix_invalid'; end if;
  r:=atum_private.company_project_reader_assert_term(p_controller,p_credential_digest,p_executor,
    (p_input->>'holderId')::uuid,p_input->>'leaseToken',(p_input->>'assignmentEpoch')::bigint);
  if p_input->>'companyId'<>r.company::text or p_input->>'projectId'<>r.project::text
    or r.trust<>'active' or r.session_state<>'active' then raise exception 'matrix_denied'; end if;
  perform atum_private.company_project_source_publication_refresh(r.company,r.project);
  select * into w from atum_private.company_workspaces where principal=r.company for share;
  select * into ss from atum_private.company_project_source_sets where company=r.company and project=r.project for share;
  select * into ps from atum_private.company_project_summary_sets_v4 where company=r.company and project=r.project for update;
  select greatest(1,max(publication_generation)) into v_publication
    from atum_private.company_project_sources where company=r.company and project=r.project
      and atum_private.company_project_source_current(id);
  v_snapshot:=atum_private.company_project_board_snapshot_v4(r.company,r.project);
  if (p_input->>'authorityGeneration')::bigint<>w.generation
    or (p_input->>'sourceGeneration')::bigint<>ss.generation
    or (p_input->>'publicationGeneration')::bigint<>v_publication
    or (p_input->>'boardRevision')::bigint<>(v_snapshot->>'boardRevision')::bigint
    or (p_input->>'projectionRevision')::bigint<>ps.projection_revision
    or p_input->>'cardRevisionDigest'<>v_snapshot->>'cardRevisionDigest'
    or p_input->'acceptedTasks' is distinct from v_snapshot->'acceptedTasks'
    or p_input->'suggestedTasks' is distinct from v_snapshot->'suggestedTasks'
    then raise exception 'matrix_denied'; end if;
  if exists(select 1 from atum_private.company_project_sources src
      left join atum_private.company_project_reader_receipts receipt
        on receipt.company=src.company and receipt.project=src.project and receipt.source=src.id
      where src.company=r.company and src.project=r.project
        and atum_private.company_project_source_current(src.id)
        and (receipt.source is null or receipt.state<>'live'
          or not atum_private.company_project_reader_receipt_current(
            r.executor,src.id,w.generation,ss.generation,r.assignment_epoch)))
    then raise exception 'matrix_denied'; end if;
  if not atum_private.company_project_summary_evidence_valid_v4(r.company,r.project,p_input->'decisions',array['decision'])
    or not atum_private.company_project_summary_evidence_valid_v4(r.company,r.project,p_input->'openQuestions',array['open_question'])
    or not atum_private.company_project_summary_evidence_valid_v4(r.company,r.project,p_input->'fileNotes',array['file_note'])
    or jsonb_typeof(p_input->'goal')<>'object' then raise exception 'matrix_invalid'; end if;
  v_evidence:=encode(extensions.digest(convert_to(jsonb_build_object('goal',p_input->'goal',
    'decisions',p_input->'decisions','openQuestions',p_input->'openQuestions','fileNotes',p_input->'fileNotes')::text,
    'UTF8'),'sha256'),'hex');
  if p_input->>'evidenceDigest'<>v_evidence then raise exception 'matrix_denied'; end if;
  if jsonb_typeof(p_input->'gaps')<>'array' or jsonb_array_length(p_input->'gaps')>10
    or exists(select 1 from jsonb_array_elements_text(p_input->'gaps') g where g not in
      ('history_gap','source_stale','publication_revoked','unsupported_format','board_stale','hidden_task','reader_unavailable'))
    then raise exception 'matrix_invalid'; end if;
  begin v_observed:=(p_input->>'observedAt')::timestamptz;
  exception when others then raise exception 'matrix_invalid'; end;
  if v_observed<clock_timestamp()-interval '5 minutes' or v_observed>clock_timestamp()+interval '1 minute'
    then raise exception 'matrix_denied'; end if;
  if ps.current_version>0 then
    select * into v_prior from atum_private.company_project_summary_versions_v4
      where company=r.company and project=r.project and version=ps.current_version;
    if v_prior.card_revision_digest=p_input->>'cardRevisionDigest'
      and v_prior.evidence_digest=p_input->>'evidenceDigest'
      and v_prior.authority_generation=w.generation and v_prior.source_generation=ss.generation
      and v_prior.publication_generation=v_publication and v_prior.board_revision=(p_input->>'boardRevision')::bigint
      and v_prior.projection_revision=ps.projection_revision then
      return jsonb_build_object('schemaVersion',4,'accepted',true,'briefVersion',v_prior.version,
        'boardRevision',v_prior.board_revision,'projectionRevision',v_prior.projection_revision,
        'cardRevisionDigest',v_prior.card_revision_digest,'evidenceDigest',v_prior.evidence_digest,
        'asOf',to_char(v_prior.as_of at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'));
    end if;
  end if;
  v_version:=ps.current_version+1;
  insert into atum_private.company_project_summary_versions_v4(company,project,version,reader,
    authority_generation,source_generation,publication_generation,board_revision,projection_revision,
    assignment_epoch,card_revision_digest,evidence_digest,as_of,input)
  values(r.company,r.project,v_version,r.executor,w.generation,ss.generation,v_publication,
    (p_input->>'boardRevision')::bigint,ps.projection_revision,r.assignment_epoch,
    p_input->>'cardRevisionDigest',p_input->>'evidenceDigest',v_observed,p_input);
  update atum_private.company_project_summary_sets_v4 set current_version=v_version,updated_at=clock_timestamp()
    where company=r.company and project=r.project;
  return jsonb_build_object('schemaVersion',4,'accepted',true,'briefVersion',v_version,
    'boardRevision',(p_input->>'boardRevision')::bigint,'projectionRevision',ps.projection_revision,
    'cardRevisionDigest',p_input->>'cardRevisionDigest','evidenceDigest',p_input->>'evidenceDigest',
    'asOf',to_char(v_observed at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'));
end $$;

create function atum_private.company_project_brain_marker_v4(
  p_company uuid,p_project uuid,p_state text,p_gaps jsonb
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare w atum_private.company_workspaces;ss atum_private.company_project_source_sets;
  b atum_private.company_boards;ps atum_private.company_project_summary_sets_v4;
begin
  select * into w from atum_private.company_workspaces where principal=p_company;
  select * into ss from atum_private.company_project_source_sets where company=p_company and project=p_project;
  select * into b from atum_private.company_boards where company=p_company;
  select * into ps from atum_private.company_project_summary_sets_v4 where company=p_company and project=p_project;
  return jsonb_build_object('schemaVersion',4,'companyId',p_company,'projectId',p_project,
    'authorityGeneration',w.generation,'sourceGeneration',coalesce(ss.generation,0),
    'publicationGeneration',coalesce((select max(publication_generation) from atum_private.company_project_sources
      where company=p_company and project=p_project),0),'boardRevision',b.revision,
    'projectionRevision',ps.projection_revision,'coverage',jsonb_build_object('state',p_state,
      'sourceAsOf',null,'boardAsOf',null,'lastCheckedAt',null,'gaps',p_gaps));
end $$;

create function atum.company_project_brain_read_v4(
  p_actor uuid,p_company uuid,p_project uuid
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_authority jsonb;ps atum_private.company_project_summary_sets_v4;
  v atum_private.company_project_summary_versions_v4;v_snapshot jsonb;v_source_as_of timestamptz;
  v_publication bigint;v_corrections jsonb;v_state text;v_gaps jsonb;
begin
  v_authority:=atum_private.company_project_source_authority(p_actor,p_company,p_project,false);
  perform atum_private.company_project_sources_seed(p_company,p_project);
  select * into ps from atum_private.company_project_summary_sets_v4 where company=p_company and project=p_project;
  if ps.current_version=0 then return atum_private.company_project_brain_marker_v4(
    p_company,p_project,'pending',jsonb_build_array('reader_unavailable')); end if;
  select * into v from atum_private.company_project_summary_versions_v4
    where company=p_company and project=p_project and version=ps.current_version;
  v_snapshot:=atum_private.company_project_board_snapshot_v4(p_company,p_project);
  select greatest(1,max(publication_generation)) into v_publication from atum_private.company_project_sources
    where company=p_company and project=p_project and atum_private.company_project_source_current(id);
  select min(observed_at) into v_source_as_of from atum_private.company_project_reader_receipts receipt
    join atum_private.company_project_sources src on src.company=receipt.company and src.project=receipt.project
      and src.id=receipt.source
    where receipt.company=p_company and receipt.project=p_project
      and receipt.state='live'
      and atum_private.company_project_source_current(src.id)
      and atum_private.company_project_reader_receipt_current(v.reader,src.id,v.authority_generation,
        v.source_generation,v.assignment_epoch);
  if v.authority_generation<>(v_authority->>'authorityGeneration')::bigint
    or v.source_generation<>coalesce((select generation from atum_private.company_project_source_sets
      where company=p_company and project=p_project),0)
    or v.publication_generation<>v_publication
    or v.board_revision<>(v_snapshot->>'boardRevision')::bigint
    or v.projection_revision<>ps.projection_revision
    or v.card_revision_digest<>v_snapshot->>'cardRevisionDigest' or v_source_as_of is null then
    return atum_private.company_project_brain_marker_v4(p_company,p_project,'stale',
      jsonb_build_array(case when v.board_revision<>(v_snapshot->>'boardRevision')::bigint
        or v.projection_revision<>ps.projection_revision then 'board_stale' else 'source_stale' end));
  end if;
  select coalesce(jsonb_agg(jsonb_build_object('correctionId',c.id,'createdVersion',c.created_version,
      'targetKind',c.target_kind,'targetItemId',c.target_item,'text',c.text,
      'authorMemberRef',mr.member_ref,'createdAt',to_char(c.created_at at time zone 'UTC',
        'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),'carried',c.created_version<>v.version) order by c.created_at,c.id),'[]'::jsonb)
    into v_corrections from atum_private.company_project_summary_corrections_v4 c
    join atum_private.company_member_refs mr on mr.company=c.company and mr.member=c.actor
    where c.company=p_company and c.project=p_project and c.created_version<=v.version;
  v_gaps:=v.input->'gaps';v_state:=case when jsonb_array_length(v_gaps)=0 then 'live' else 'partial' end;
  return jsonb_build_object('schemaVersion',4,'companyId',p_company,'projectId',p_project,
    'authorityGeneration',v.authority_generation,'sourceGeneration',v.source_generation,
    'publicationGeneration',v.publication_generation,'boardRevision',v.board_revision,
    'projectionRevision',v.projection_revision,'coverage',jsonb_build_object('state',v_state,
      'sourceAsOf',to_char(v_source_as_of at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
      'boardAsOf',v_snapshot->>'boardAsOf','lastCheckedAt',to_char(v.as_of at time zone 'UTC',
        'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),'gaps',v_gaps),
    'brief',jsonb_build_object('version',v.version,'asOf',to_char(least(v.as_of,v_source_as_of)
      at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),'freshness',jsonb_build_object(
        'sourceAsOf',to_char(v_source_as_of at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
        'boardAsOf',v_snapshot->>'boardAsOf','boardRevision',v.board_revision,
        'cardRevisionDigest',v.card_revision_digest,'evidenceDigest',v.evidence_digest),
      'goal',v.input->'goal','tasks',jsonb_build_object('accepted',v.input->'acceptedTasks',
        'suggested',v.input->'suggestedTasks','overdueAcceptedCount',v_snapshot->'overdueAcceptedCount'),
      'decisions',v.input->'decisions','openQuestions',v.input->'openQuestions',
      'fileNotes',v.input->'fileNotes','corrections',v_corrections));
end $$;

create function atum.company_project_brief_correct_v4(
  p_actor uuid,p_company uuid,p_project uuid,p_input jsonb
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare ps atum_private.company_project_summary_sets_v4;v atum_private.company_project_summary_versions_v4;
  v_prior atum_private.company_project_summary_requests_v4;v_request uuid;v_items jsonb;v_next bigint;
begin
  perform atum_private.company_project_source_authority(p_actor,p_company,p_project,false);
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k) is distinct from
      array['expectedBoardRevision','expectedBriefVersion','expectedSourceGeneration','requestId',
        'schemaVersion','targetItemId','targetKind','text']
    or p_input->>'schemaVersion'<>'4' or p_input->>'targetKind' not in ('decision','open_question')
    or p_input->>'requestId'!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or p_input->>'targetItemId'!~'^[a-f0-9]{64}$'
    or char_length(p_input->>'text') not between 1 and 500 then raise exception 'matrix_invalid'; end if;
  v_request:=(p_input->>'requestId')::uuid;
  select * into v_prior from atum_private.company_project_summary_requests_v4
    where actor=p_actor and request=v_request;
  if found then
    if v_prior.company<>p_company or v_prior.project<>p_project or v_prior.input<>p_input
      then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
    return atum.company_project_brain_read_v4(p_actor,p_company,p_project);
  end if;
  select * into ps from atum_private.company_project_summary_sets_v4
    where company=p_company and project=p_project for update;
  select * into v from atum_private.company_project_summary_versions_v4
    where company=p_company and project=p_project and version=ps.current_version;
  if v.version is null or v.version<>(p_input->>'expectedBriefVersion')::bigint
    or v.board_revision<>(p_input->>'expectedBoardRevision')::bigint
    or v.source_generation<>(p_input->>'expectedSourceGeneration')::bigint
    then raise exception 'matrix_conflict' using errcode='PT409'; end if;
  v_items:=case when p_input->>'targetKind'='decision' then v.input->'decisions' else v.input->'openQuestions' end;
  if not exists(select 1 from jsonb_array_elements(v_items) i where i->>'itemId'=p_input->>'targetItemId')
    then raise exception 'matrix_not_found' using errcode='PT404'; end if;
  if (select count(*) from atum_private.company_project_summary_corrections_v4
      where company=p_company and project=p_project)>=100 then raise exception 'matrix_limit' using errcode='PT429'; end if;
  v_next:=ps.current_version+1;
  insert into atum_private.company_project_summary_versions_v4(company,project,version,reader,
    authority_generation,source_generation,publication_generation,board_revision,projection_revision,
    assignment_epoch,card_revision_digest,evidence_digest,as_of,input)
  values(v.company,v.project,v_next,v.reader,v.authority_generation,v.source_generation,
    v.publication_generation,v.board_revision,v.projection_revision,v.assignment_epoch,
    v.card_revision_digest,v.evidence_digest,v.as_of,v.input);
  insert into atum_private.company_project_summary_corrections_v4(
    actor,company,project,created_version,target_kind,target_item,text)
  values(p_actor,p_company,p_project,v_next,p_input->>'targetKind',p_input->>'targetItemId',p_input->>'text');
  update atum_private.company_project_summary_sets_v4 set current_version=v_next,updated_at=clock_timestamp()
    where company=p_company and project=p_project;
  insert into atum_private.company_project_summary_requests_v4(actor,request,company,project,input)
    values(p_actor,v_request,p_company,p_project,p_input);
  return atum.company_project_brain_read_v4(p_actor,p_company,p_project);
end $$;

create function atum.company_project_task_open_v4(
  p_actor uuid,p_company uuid,p_project uuid,p_card uuid
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.company_board_cards;
begin
  perform atum_private.company_project_source_authority(p_actor,p_company,p_project,false);
  select * into c from atum_private.company_board_cards where company=p_company and id=p_card and project=p_project;
  if not found or not atum_private.company_board_card_visible(p_actor,c) then raise exception 'matrix_not_found'; end if;
  return atum_private.company_project_task_ref_v4(c);
end $$;

revoke all on function atum_private.company_project_summary_set_ensure(),
  atum_private.company_project_summary_board_changed(),
  atum_private.company_project_board_card_publishable(atum_private.company_board_cards,uuid),
  atum_private.company_project_task_ref_v4(atum_private.company_board_cards),
  atum_private.company_project_board_snapshot_v4(uuid,uuid),
  atum_private.company_project_summary_evidence_valid_v4(uuid,uuid,jsonb,text[]),
  atum_private.company_project_brain_marker_v4(uuid,uuid,text,jsonb),
  atum.company_project_summary_commit_v4(uuid,text,uuid,jsonb),
  atum.company_project_brain_read_v4(uuid,uuid,uuid),
  atum.company_project_brief_correct_v4(uuid,uuid,uuid,jsonb),
  atum.company_project_task_open_v4(uuid,uuid,uuid,uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.company_project_summary_commit_v4(uuid,text,uuid,jsonb),
  atum.company_project_brain_read_v4(uuid,uuid,uuid),
  atum.company_project_brief_correct_v4(uuid,uuid,uuid,jsonb),
  atum.company_project_task_open_v4(uuid,uuid,uuid,uuid) to service_role;

commit;
