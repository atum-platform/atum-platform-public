-- Team Space T3b2: separately custodied, power-0 hosted project source reader.
-- No model, brief, message send, file-byte copy, deployment or activation.
begin;

create table atum_private.company_project_readers (
  company uuid not null,
  project uuid not null,
  executor uuid not null unique default gen_random_uuid(),
  principal uuid not null unique references atum.principals(id),
  controller uuid not null references atum_private.cloud_controllers(id),
  issuer text not null,
  mas_user text not null check (mas_user ~ '^[A-Za-z0-9]{1,64}$'),
  matrix_user text not null unique check (matrix_user ~ '^@[!-9;-~]{1,255}:[!-~]{1,255}$'),
  device text not null unique default upper('ATUM_PROJECT_READER_'||gen_random_uuid()::text),
  assignment_epoch bigint not null default 1 check (assignment_epoch between 1 and 9007199254740991),
  assignment_state text not null default 'active'
    check (assignment_state in ('active','draining','released')),
  session_state text not null default 'creating'
    check (session_state in ('creating','rotating','active','revoking','revoked')),
  session_operation uuid,
  session_action text check (session_action in ('create','rotate')),
  last_session_operation uuid,
  last_session_expires timestamptz,
  session_id text unique check (session_id is null or session_id ~ '^[A-Za-z0-9]{1,255}$'),
  session_expires timestamptz,
  store_generation bigint not null default 1 check (store_generation between 1 and 9007199254740991),
  trust text not null default 'pending' check (trust in ('pending','active','recovery_needed')),
  lease_holder uuid,
  lease_token text check (lease_token is null or
    length(lease_token) between 32 and 512 and lease_token ~ '^[A-Za-z0-9_-]+$'),
  lease_generation bigint not null default 0 check (lease_generation between 0 and 9007199254740991),
  lease_acquired timestamptz,
  lease_expires timestamptz,
  created_at timestamptz not null default clock_timestamp(),
  primary key (company,project),
  foreign key (company,project) references atum_private.company_project_source_sets(company,project),
  unique (issuer,mas_user),
  check ((session_operation is null)=(session_action is null)),
  check ((lease_holder is null)=(lease_token is null)),
  check ((lease_holder is null)=(lease_acquired is null)),
  check ((lease_holder is null)=(lease_expires is null))
);
create index company_project_readers_work_idx
  on atum_private.company_project_readers(assignment_state,company,project);

create table atum_private.company_project_reader_custody (
  reader uuid not null references atum_private.company_project_readers(executor),
  assignment_epoch bigint not null check (assignment_epoch between 1 and 9007199254740991),
  generation bigint not null check (generation between 1 and 9007199254740991),
  sealed text not null check (length(sealed) between 64 and 8192 and sealed ~ '^[A-Za-z0-9_-]+$'),
  created_at timestamptz not null default clock_timestamp(),
  primary key (reader,assignment_epoch)
);

create table atum_private.company_project_reader_memberships (
  reader uuid not null references atum_private.company_project_readers(executor),
  company uuid not null,
  project uuid not null,
  source uuid not null,
  channel uuid not null,
  desired boolean not null,
  reconciled_desired boolean,
  reconciled_authority_generation bigint not null default 0
    check (reconciled_authority_generation between 0 and 9007199254740991),
  reconciled_channel_generation bigint not null default 0
    check (reconciled_channel_generation between 0 and 9007199254740991),
  reconciled_source_generation bigint not null default 0
    check (reconciled_source_generation between 0 and 9007199254740991),
  reconciled_assignment_epoch bigint not null default 0
    check (reconciled_assignment_epoch between 0 and 9007199254740991),
  reconciled_room text check (reconciled_room is null or reconciled_room ~ '^![!-9;-~]{1,255}:[!-~]{1,255}$'),
  policy_witness text check (policy_witness is null or policy_witness ~ '^[a-f0-9]{64}$'),
  updated_at timestamptz not null default clock_timestamp(),
  primary key (reader,source),
  foreign key (company,project,source)
    references atum_private.company_project_sources(company,project,id),
  foreign key (company,channel) references atum_private.company_channels(company,id),
  check ((reconciled_desired is null)=(reconciled_room is null)),
  check ((reconciled_desired is null)=(policy_witness is null))
);
create index company_project_reader_memberships_work_idx
  on atum_private.company_project_reader_memberships(company,channel,desired,reader,source);

create table atum_private.company_project_reader_receipts (
  company uuid not null,
  project uuid not null,
  source uuid not null,
  reader uuid not null references atum_private.company_project_readers(executor),
  kind text not null check (kind in ('channel','company_file')),
  state text not null check (state in ('live','paused','attention')),
  gap_code text check (gap_code is null or gap_code in (
    'assignment_unavailable','lease_contention','roster_unresolved','backfill_pending',
    'history_gap','join_changed','file_unavailable','receipt_pending','reader_unavailable'
  )),
  authority_generation bigint not null check (authority_generation between 1 and 9007199254740991),
  source_generation bigint not null check (source_generation between 1 and 9007199254740991),
  assignment_epoch bigint not null check (assignment_epoch between 1 and 9007199254740991),
  room text check (room is null or room ~ '^![!-9;-~]{1,255}:[!-~]{1,255}$'),
  through_event text check (through_event is null or
    length(through_event) between 2 and 512 and through_event ~ '^\$[!-~]+$'),
  file uuid references atum_private.company_drive_files(id),
  file_revision integer,
  file_sha256 text check (file_sha256 is null or file_sha256 ~ '^[a-f0-9]{64}$'),
  file_size integer check (file_size is null or file_size between 0 and 20971520),
  policy_witness text check (policy_witness is null or policy_witness ~ '^[a-f0-9]{64}$'),
  observed_at timestamptz not null,
  input jsonb not null,
  updated_at timestamptz not null default clock_timestamp(),
  primary key (company,project,source),
  foreign key (company,project,source)
    references atum_private.company_project_sources(company,project,id),
  foreign key (company,project) references atum_private.company_project_readers(company,project),
  check ((state='live')=(gap_code is null)),
  check ((kind='channel' and (state<>'live' or room is not null and through_event is not null
      and policy_witness is not null) and file is null and file_revision is null
      and file_sha256 is null and file_size is null)
    or (kind='company_file' and room is null and through_event is null and policy_witness is null
      and (state<>'live' or file is not null and file_revision=1
        and file_sha256 is not null and file_size is not null)))
);

create table atum_private.company_project_reader_file_grants (
  token_digest text primary key references atum_private.company_drive_file_grants(token_digest) on delete cascade,
  reader uuid not null references atum_private.company_project_readers(executor),
  company uuid not null,
  project uuid not null,
  source uuid not null,
  file uuid not null references atum_private.company_drive_files(id),
  authority_generation bigint not null check (authority_generation between 1 and 9007199254740991),
  source_generation bigint not null check (source_generation between 1 and 9007199254740991),
  assignment_epoch bigint not null check (assignment_epoch between 1 and 9007199254740991),
  lease_generation bigint not null check (lease_generation between 1 and 9007199254740991),
  expires_at timestamptz not null,
  created_at timestamptz not null default clock_timestamp(),
  foreign key (company,project,source)
    references atum_private.company_project_sources(company,project,id),
  foreign key (company,project) references atum_private.company_project_readers(company,project)
);
create index company_project_reader_file_grants_reader_idx
  on atum_private.company_project_reader_file_grants(reader,source,expires_at);

alter table atum_private.company_project_readers enable row level security;
alter table atum_private.company_project_reader_custody enable row level security;
alter table atum_private.company_project_reader_memberships enable row level security;
alter table atum_private.company_project_reader_receipts enable row level security;
alter table atum_private.company_project_reader_file_grants enable row level security;
revoke all on atum_private.company_project_readers,
  atum_private.company_project_reader_custody,
  atum_private.company_project_reader_memberships,
  atum_private.company_project_reader_receipts,
  atum_private.company_project_reader_file_grants
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum_private.company_project_reader_human_guard() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform pg_advisory_xact_lock(hashtextextended('human-matrix-user:'||new.matrix_user,229));
  if exists(select 1 from atum_private.company_project_readers r
    where r.matrix_user=new.matrix_user or (r.issuer=new.issuer and r.mas_user=new.mas_user)) then
    raise exception 'matrix_conflict' using errcode='PT409';
  end if;
  return new;
end $$;

create function atum_private.company_project_reader_ready_room(
  p_company uuid,p_channel uuid
) returns text
language sql security definer set search_path=pg_catalog,pg_temp stable as $$
  select cr.room
  from atum_private.company_channel_rooms cr
  join atum_private.company_channels ch
    on ch.company=cr.company and ch.id=cr.channel
  join atum_private.company_workspaces w on w.principal=ch.company
  join atum_private.company_channel_manager m
    on m.singleton and m.assignment_state='active'
  where cr.company=p_company and cr.channel=p_channel
    and cr.room is not null and cr.policy_witness is not null
    and ch.state in ('active','archived')
    and cr.reconciled_authority_generation=w.generation
    and cr.reconciled_channel_generation=ch.generation
    and cr.reconciled_manager_epoch=m.assignment_epoch
    and cr.reconciled_channel_state=ch.state
    and to_jsonb(cr.reconciled_members)=coalesce((
      select jsonb_agg(cm.member order by cm.member)
      from atum_private.company_memberships cm
      join atum.principals h on h.id=cm.member
      where cm.company=p_company and cm.state='active'
        and h.kind='human' and h.state='active'
    ),'[]'::jsonb)
    and to_jsonb(cr.reconciled_exclusions)=coalesce((
      select jsonb_agg(x.member order by x.member)
      from atum_private.company_member_removal_channels x
      join atum_private.company_memberships cm
        on cm.company=x.company and cm.member=x.member
      where x.company=p_company and x.channel=p_channel
        and cm.state in ('revoking','removed')
    ),'[]'::jsonb)
$$;

create function atum_private.company_project_reader_work_item(
  r atum_private.company_project_readers
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare authority_generation bigint; source_generation bigint; sources_value jsonb;
begin
  select w.generation,s.generation into authority_generation,source_generation
    from atum_private.company_workspaces w
    join atum_private.company_project_source_sets s on s.company=w.principal
    where s.company=r.company and s.project=r.project;
  if not found then raise exception 'matrix_denied'; end if;
  select coalesce(jsonb_agg(q.value order by q.kind,q.source_id),'[]'::jsonb)
    into sources_value
    from (
      select s.kind,s.id source_id,
        case when s.kind='channel' then
          jsonb_build_object('sourceId',s.id,'kind','channel','channelId',s.channel,
            'roomState',case when ready.room is null then 'unresolved' else 'ready' end,
            'membershipState',case
              when rm.desired=false then 'remove'
              when ready.room is not null and rm.reconciled_desired=true
                and rm.reconciled_authority_generation=authority_generation
                and rm.reconciled_channel_generation=ch.generation
                and rm.reconciled_source_generation=source_generation
                and rm.reconciled_assignment_epoch=r.assignment_epoch
                and rm.reconciled_room=ready.room then 'ready'
              else 'pending' end
          ) || case when ready.room is null then '{}'::jsonb
            else jsonb_build_object('roomId',ready.room) end
        else jsonb_build_object('sourceId',s.id,'kind','company_file',
          'channelId',s.channel,'file',atum_private.company_drive_file_ref(f),
          'state',case when f.state='published' and f.revision=1 then 'ready' else 'unavailable' end)
        end value
      from atum_private.company_project_sources s
      join atum_private.company_channels ch
        on ch.company=s.company and ch.id=s.channel
      left join atum_private.company_drive_files f on f.id=s.file
      left join atum_private.company_project_reader_memberships rm
        on rm.reader=r.executor and rm.source=s.id
      left join lateral (
        select atum_private.company_project_reader_ready_room(s.company,s.channel) room
      ) ready on true
      where s.company=r.company and s.project=r.project and s.state='active'
    ) q;
  if jsonb_array_length(sources_value)=0 or jsonb_array_length(sources_value)>2 then
    raise exception 'matrix_unavailable' using errcode='PT503';
  end if;
  return jsonb_build_object('companyId',r.company,'projectId',r.project,
    'authorityGeneration',authority_generation,'sourceGeneration',source_generation,
    'assignment',atum_private.company_project_reader_projection(r),'sources',sources_value,
    '_issuer',r.issuer,'_masUser',r.mas_user,'_sessionId',r.session_id);
end $$;

create function atum_private.company_project_reader_receipt_current(
  p_reader uuid,p_source uuid,p_authority_generation bigint,
  p_source_generation bigint,p_assignment_epoch bigint
) returns boolean
language sql security definer set search_path=pg_catalog,pg_temp stable as $$
  select exists(
    select 1
    from atum_private.company_project_reader_receipts x
    join atum_private.company_project_sources s
      on s.company=x.company and s.project=x.project and s.id=x.source
    join atum_private.company_project_readers r on r.executor=x.reader
    left join atum_private.company_drive_files f on f.id=s.file
    left join atum_private.company_channels ch
      on ch.company=s.company and ch.id=s.channel
    left join atum_private.company_project_reader_memberships rm
      on rm.reader=r.executor and rm.source=s.id
    where x.reader=p_reader and x.source=p_source and s.state='active'
      and r.assignment_state in ('active','draining')
      and x.authority_generation=p_authority_generation
      and x.source_generation=p_source_generation
      and x.assignment_epoch=p_assignment_epoch
      and (x.state<>'live' or (
        r.trust='active' and r.session_state='active' and r.session_expires>clock_timestamp()
        and r.lease_expires>clock_timestamp()
        and exists(select 1 from atum_private.company_project_reader_custody custody
          where custody.reader=r.executor and custody.assignment_epoch=r.assignment_epoch)
        and ((s.kind='company_file' and f.state='published' and f.revision=1
            and x.file=f.id and x.file_revision=f.revision
            and x.file_sha256=f.sha256 and x.file_size=f.byte_size)
          or (s.kind='channel'
            and x.room=atum_private.company_project_reader_ready_room(s.company,s.channel)
            and rm.reconciled_desired=true
            and rm.reconciled_authority_generation=p_authority_generation
            and rm.reconciled_channel_generation=ch.generation
            and rm.reconciled_source_generation=p_source_generation
            and rm.reconciled_assignment_epoch=p_assignment_epoch
            and rm.reconciled_room=x.room and rm.policy_witness=x.policy_witness))))
  )
$$;

create function atum.company_project_reader_work(
  p_controller uuid,p_credential_digest text,p_after_company uuid default null,
  p_after_project uuid default null
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare values_json jsonb; value_count integer; next_value jsonb;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    or (p_after_company is null)<>(p_after_project is null) then raise exception 'matrix_denied'; end if;
  with candidates as (
    select r.*,atum_private.company_project_reader_work_item(r) value
      from atum_private.company_project_readers r
    where r.controller=p_controller and r.assignment_state in ('active','draining')
      and (p_after_company is null or (r.company,r.project)>(p_after_company,p_after_project))
      and exists(select 1 from atum_private.company_project_sources s
        where s.company=r.company and s.project=r.project and s.state='active')
    order by r.company,r.project limit 101
  ), numbered as (
    select c.*,row_number() over(order by c.company,c.project) position from candidates c
  )
  select coalesce(jsonb_agg(n.value
      order by n.company,n.project) filter(where n.position<=100),'[]'::jsonb),
    count(*),
    (jsonb_agg(jsonb_build_object('companyId',n.company,'projectId',n.project)
      order by n.company,n.project) filter(where n.position=100))->0
    into values_json,value_count,next_value from numbered n;
  return jsonb_build_object('schemaVersion',2,'readers',values_json,
    'nextCursor',case when value_count>100 then next_value else null end);
end $$;

create function atum_private.company_project_reader_status_document(
  p_actor uuid,p_company uuid,p_project uuid
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare authority jsonb; current_authority_generation bigint; current_source_generation bigint;
  r atum_private.company_project_readers; sources_value jsonb; active_count integer;
  current_live integer; current_paused integer; current_attention integer;
  last_ingested timestamptz; attention_gap text; paused_gap text; coverage jsonb;
begin
  authority:=atum_private.company_project_source_authority(p_actor,p_company,p_project,false);
  current_authority_generation:=(authority->>'authorityGeneration')::bigint;
  select coalesce(s.generation,0) into current_source_generation
    from (select 1) seed left join atum_private.company_project_source_sets s
      on s.company=p_company and s.project=p_project;
  select * into r from atum_private.company_project_readers
    where company=p_company and project=p_project and assignment_state in ('active','draining');
  select count(*) filter(where s.state='active'),
    count(*) filter(where s.state='active' and r.executor is not null
      and atum_private.company_project_reader_receipt_current(
        r.executor,s.id,current_authority_generation,current_source_generation,r.assignment_epoch)
      and x.state='live'),
    count(*) filter(where s.state='active' and r.executor is not null
      and atum_private.company_project_reader_receipt_current(
        r.executor,s.id,current_authority_generation,current_source_generation,r.assignment_epoch)
      and x.state='paused'),
    count(*) filter(where s.state='active' and r.executor is not null
      and atum_private.company_project_reader_receipt_current(
        r.executor,s.id,current_authority_generation,current_source_generation,r.assignment_epoch)
      and x.state='attention'),
    max(x.observed_at) filter(where s.state='active' and r.executor is not null
      and atum_private.company_project_reader_receipt_current(
        r.executor,s.id,current_authority_generation,current_source_generation,r.assignment_epoch)),
    min(x.gap_code) filter(where s.state='active' and r.executor is not null
      and atum_private.company_project_reader_receipt_current(
        r.executor,s.id,current_authority_generation,current_source_generation,r.assignment_epoch)
      and x.state='attention'),
    min(x.gap_code) filter(where s.state='active' and r.executor is not null
      and atum_private.company_project_reader_receipt_current(
        r.executor,s.id,current_authority_generation,current_source_generation,r.assignment_epoch)
      and x.state='paused')
    into active_count,current_live,current_paused,current_attention,last_ingested,attention_gap,paused_gap
    from atum_private.company_project_sources s
    left join atum_private.company_project_reader_receipts x
      on x.company=s.company and x.project=s.project and x.source=s.id
    where s.company=p_company and s.project=p_project;
  coverage:=case
    when active_count=0 then jsonb_build_object('state','empty')
    when current_attention>0 then jsonb_build_object('state','attention','gapCode',attention_gap)
      || case when last_ingested is null then '{}'::jsonb else jsonb_build_object('lastIngestedAt',last_ingested) end
    when current_paused>0 then jsonb_build_object('state','paused','gapCode',paused_gap)
      || case when last_ingested is null then '{}'::jsonb else jsonb_build_object('lastIngestedAt',last_ingested) end
    when current_live=active_count then jsonb_build_object('state','live','lastIngestedAt',last_ingested)
    else jsonb_build_object('state','pending') end;
  select coalesce(jsonb_agg(
    jsonb_build_object('sourceId',s.id,'kind',s.kind,'state',s.state,'channelId',s.channel,
      'receiptState',case
        when s.state='withdrawn' then 'stale'
        when r.executor is null or x.source is null then 'none'
        when not atum_private.company_project_reader_receipt_current(
          r.executor,s.id,current_authority_generation,current_source_generation,r.assignment_epoch) then 'stale'
        else x.state end)
      || case when s.kind='company_file' then jsonb_build_object('file',atum_private.company_drive_file_ref(f))
        else '{}'::jsonb end
      || case when x.observed_at is null then '{}'::jsonb else jsonb_build_object('lastIngestedAt',x.observed_at) end
      || case when x.gap_code is null then '{}'::jsonb else jsonb_build_object('gapCode',x.gap_code) end
      order by s.enrolled_at,s.id
    ),'[]'::jsonb) into sources_value
    from atum_private.company_project_sources s
    left join atum_private.company_drive_files f on f.id=s.file
    left join atum_private.company_project_reader_receipts x
      on x.company=s.company and x.project=s.project and x.source=s.id
    where s.company=p_company and s.project=p_project;
  return jsonb_build_object('schemaVersion',2,'companyId',p_company,'projectId',p_project,
    'authorityGeneration',current_authority_generation,'sourceGeneration',current_source_generation,
    'coverage',coverage,'sources',sources_value);
end $$;

create function atum.company_project_reader_status_read(
  p_actor uuid,p_company uuid,p_project uuid
) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
  select atum_private.company_project_reader_status_document(p_actor,p_company,p_project)
$$;
create trigger company_project_reader_human_guard
before insert or update on atum_private.human_matrix_users
for each row execute function atum_private.company_project_reader_human_guard();

create function atum_private.company_project_reader_agent_guard() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform pg_advisory_xact_lock(hashtextextended('human-matrix-user:'||new.matrix_user,229));
  if exists(select 1 from atum_private.company_project_readers r
    where r.matrix_user=new.matrix_user or (r.issuer=new.issuer and r.mas_user=new.mas_user)) then
    raise exception 'matrix_conflict' using errcode='PT409';
  end if;
  return new;
end $$;
create trigger company_project_reader_agent_guard
before insert or update on atum.matrix_agents
for each row execute function atum_private.company_project_reader_agent_guard();

create function atum_private.company_project_reader_manager_guard() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform pg_advisory_xact_lock(hashtextextended('human-matrix-user:'||new.matrix_user,229));
  if exists(select 1 from atum_private.company_project_readers r
    where r.matrix_user=new.matrix_user or (r.issuer=new.issuer and r.mas_user=new.mas_user)) then
    raise exception 'matrix_conflict' using errcode='PT409';
  end if;
  return new;
end $$;
create trigger company_project_reader_manager_guard
before insert or update on atum_private.company_channel_manager
for each row execute function atum_private.company_project_reader_manager_guard();

create function atum_private.company_project_reader_identity_guard() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform pg_advisory_xact_lock(hashtextextended('human-matrix-user:'||new.matrix_user,229));
  if exists(select 1 from atum.principal_identities i
      where i.issuer=new.issuer and i.subject=new.mas_user and i.principal<>new.principal)
    or exists(select 1 from atum_private.human_matrix_users h
      where h.matrix_user=new.matrix_user or (h.issuer=new.issuer and h.mas_user=new.mas_user))
    or exists(select 1 from atum.matrix_agents a
      where a.matrix_user=new.matrix_user or (a.issuer=new.issuer and a.mas_user=new.mas_user))
    or exists(select 1 from atum_private.company_room_services s
      where s.matrix_user=new.matrix_user or (s.issuer=new.issuer and s.mas_user=new.mas_user))
    or exists(select 1 from atum_private.company_channel_manager m
      where m.matrix_user=new.matrix_user or (m.issuer=new.issuer and m.mas_user=new.mas_user)) then
    raise exception 'matrix_denied';
  end if;
  return new;
end $$;
create trigger company_project_reader_identity_guard
before insert or update on atum_private.company_project_readers
for each row execute function atum_private.company_project_reader_identity_guard();

create function atum_private.company_project_reader_membership_sync() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare reader_id uuid;
begin
  if new.kind<>'channel' then return new; end if;
  select r.executor into reader_id from atum_private.company_project_readers r
    where r.company=new.company and r.project=new.project;
  if reader_id is null then return new; end if;
  insert into atum_private.company_project_reader_memberships(
    reader,company,project,source,channel,desired
  ) values(reader_id,new.company,new.project,new.id,new.channel,new.state='active')
  on conflict (reader,source) do update set
    channel=excluded.channel,desired=excluded.desired,updated_at=clock_timestamp();
  return new;
end $$;
create trigger company_project_reader_membership_sync
after insert or update of state,channel on atum_private.company_project_sources
for each row execute function atum_private.company_project_reader_membership_sync();

create function atum.company_project_reader_assign(
  p_controller uuid,p_credential_digest text,p_company uuid,p_project uuid,
  p_issuer text,p_mas_user text,p_matrix_user text
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_project_readers; principal_id uuid;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    or p_company is null or p_project is null or p_issuer is null
    or p_mas_user !~ '^[A-Za-z0-9]{1,64}$'
    or p_matrix_user !~ '^@[!-9;-~]{1,255}:[!-~]{1,255}$' then
    raise exception 'matrix_denied';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(
    'company-project-reader:'||p_company::text||':'||p_project::text,229));
  perform 1 from atum_private.company_project_source_sets s
    where s.company=p_company and s.project=p_project
      and exists(select 1 from atum_private.company_project_sources x
        where x.company=s.company and x.project=s.project and x.state='active') for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into r from atum_private.company_project_readers
    where company=p_company and project=p_project for update;
  if found then
    if (r.controller,r.issuer,r.mas_user,r.matrix_user)
      is distinct from (p_controller,p_issuer,p_mas_user,p_matrix_user) then
      raise exception 'matrix_request_conflict' using errcode='PT409';
    end if;
    if r.assignment_state='released' then
      update atum_private.company_project_readers set
        assignment_state='active',assignment_epoch=assignment_epoch+1,
        lease_holder=null,lease_token=null,lease_acquired=null,lease_expires=null
        where company=p_company and project=p_project returning * into r;
    end if;
  else
    insert into atum.principals(kind) values('agent') returning id into principal_id;
    insert into atum.principal_identities(issuer,subject,principal)
      values(p_issuer,p_mas_user,principal_id);
    insert into atum_private.company_project_readers(
      company,project,principal,controller,issuer,mas_user,matrix_user
    ) values(p_company,p_project,principal_id,p_controller,p_issuer,p_mas_user,p_matrix_user)
    returning * into r;
  end if;
  insert into atum_private.company_project_reader_memberships(
    reader,company,project,source,channel,desired
  ) select r.executor,s.company,s.project,s.id,s.channel,s.state='active'
    from atum_private.company_project_sources s
    where s.company=p_company and s.project=p_project and s.kind='channel'
  on conflict (reader,source) do update set desired=excluded.desired,
    channel=excluded.channel,updated_at=clock_timestamp();
  return jsonb_build_object('schemaVersion',2,'executorId',r.executor,
    'readerPrincipal',r.principal,'assignmentEpoch',r.assignment_epoch);
end $$;

create function atum_private.company_project_reader_projection(
  r atum_private.company_project_readers
) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object(
    'schemaVersion',2,'executorId',r.executor,'readerPrincipal',r.principal,
    'readerUserId',r.matrix_user,'deviceId',r.device,
    'assignmentEpoch',r.assignment_epoch,'storeGeneration',r.store_generation,
    'custodyGeneration',coalesce((select c.generation
      from atum_private.company_project_reader_custody c
      where c.reader=r.executor and c.assignment_epoch=r.assignment_epoch),0),
    'sessionState',case when r.session_state in ('active','rotating') then 'active'
      when r.session_state in ('revoking','revoked') then 'recovery_needed'
      else 'absent' end,
    'trustState',r.trust,'role','shared_project_source_reader',
    'capabilityProfile','team_space_project_sources_only'
  )
$$;

create function atum_private.company_project_reader_assert_term(
  p_controller uuid,p_digest text,p_executor uuid,p_holder uuid,p_token text,p_epoch bigint
) returns atum_private.company_project_readers
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_project_readers;
begin
  if not atum_private.cloud_controller_current(p_controller,p_digest) then
    raise exception 'matrix_denied';
  end if;
  select * into r from atum_private.company_project_readers
    where executor=p_executor for share;
  if not found or r.controller<>p_controller or r.assignment_state<>'active'
    or r.assignment_epoch<>p_epoch or r.lease_holder is distinct from p_holder
    or r.lease_token is distinct from p_token or r.lease_expires is null
    or r.lease_expires<=clock_timestamp() then raise exception 'matrix_denied'; end if;
  return r;
end $$;

create function atum.company_project_reader_controller(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_project_readers; op text; now_at timestamptz:=clock_timestamp();
  c atum_private.company_project_reader_custody; holder uuid; token text;
  epoch bigint; store_generation bigint;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or octet_length(p_input::text)>12288
    or jsonb_typeof(p_input->'operation')<>'string'
    or not atum_private.cloud_controller_current(p_controller,p_credential_digest) then
    raise exception 'matrix_denied';
  end if;
  op:=p_input->>'operation';
  select * into r from atum_private.company_project_readers
    where executor=p_executor and controller=p_controller for update;
  if not found then raise exception 'matrix_denied'; end if;
  if op='plan' then
    if (select count(*) from jsonb_object_keys(p_input))<>1 then raise exception 'matrix_invalid'; end if;
    return jsonb_build_object('schemaVersion',2,
      'reader',atum_private.company_project_reader_projection(r),
      'companyId',r.company,'projectId',r.project,
      '_issuer',r.issuer,'_masUser',r.mas_user,'_sessionId',r.session_id);
  end if;
  if op='lease-acquire' then
    if (select count(*) from jsonb_object_keys(p_input))<>3
      or jsonb_typeof(p_input->'holderId')<>'string'
      or p_input->>'holderId' !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
      or jsonb_typeof(p_input->'assignmentEpoch')<>'number' then raise exception 'matrix_invalid'; end if;
    holder:=(p_input->>'holderId')::uuid; epoch:=(p_input->>'assignmentEpoch')::bigint;
    if epoch<>r.assignment_epoch or r.assignment_state<>'active' then raise exception 'matrix_denied'; end if;
    if r.lease_expires>now_at then
      return jsonb_build_object('schemaVersion',2,'held',false,'assignmentEpoch',r.assignment_epoch);
    end if;
    update atum_private.company_project_readers set lease_holder=holder,
      lease_token=replace(gen_random_uuid()::text,'-','')||replace(gen_random_uuid()::text,'-',''),
      lease_generation=lease_generation+1,lease_acquired=now_at,
      lease_expires=now_at+interval '90 seconds'
      where executor=p_executor returning * into r;
    return jsonb_build_object('schemaVersion',2,'held',true,'executorId',r.executor,
      'holderId',r.lease_holder,'leaseToken',r.lease_token,
      'leaseGeneration',r.lease_generation,'assignmentEpoch',r.assignment_epoch,
      'acquiredAt',floor(extract(epoch from r.lease_acquired)*1000),
      'expiresAt',floor(extract(epoch from r.lease_expires)*1000));
  end if;
  if op not in ('session-abandon','session-revoked') then
    if jsonb_typeof(p_input->'holderId')<>'string'
      or p_input->>'holderId' !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
      or jsonb_typeof(p_input->'leaseToken')<>'string'
      or length(p_input->>'leaseToken') not between 32 and 512
      or p_input->>'leaseToken' !~ '^[A-Za-z0-9_-]+$'
      or jsonb_typeof(p_input->'assignmentEpoch')<>'number' then raise exception 'matrix_invalid'; end if;
    holder:=(p_input->>'holderId')::uuid; token:=p_input->>'leaseToken';
    epoch:=(p_input->>'assignmentEpoch')::bigint;
    perform atum_private.company_project_reader_assert_term(
      p_controller,p_credential_digest,p_executor,holder,token,epoch);
  end if;
  if op='lease-release' then
    if (select count(*) from jsonb_object_keys(p_input))<>4 then raise exception 'matrix_invalid'; end if;
    update atum_private.company_project_readers set lease_holder=null,lease_token=null,
      lease_acquired=null,lease_expires=null where executor=p_executor;
    return jsonb_build_object('schemaVersion',2,'held',false,'assignmentEpoch',r.assignment_epoch);
  elsif op='lease-renew' then
    if (select count(*) from jsonb_object_keys(p_input))<>4 then raise exception 'matrix_invalid'; end if;
    update atum_private.company_project_readers set lease_expires=now_at+interval '90 seconds'
      where executor=p_executor returning * into r;
    return jsonb_build_object('schemaVersion',2,'held',true,'executorId',r.executor,
      'holderId',r.lease_holder,'leaseToken',r.lease_token,
      'leaseGeneration',r.lease_generation,'assignmentEpoch',r.assignment_epoch,
      'acquiredAt',floor(extract(epoch from r.lease_acquired)*1000),
      'expiresAt',floor(extract(epoch from r.lease_expires)*1000));
  elsif op='session-begin' then
    if (select count(*) from jsonb_object_keys(p_input))<>6
      or p_input->>'action' not in ('create','rotate')
      or jsonb_typeof(p_input->'storeGeneration')<>'number' then raise exception 'matrix_invalid'; end if;
    store_generation:=(p_input->>'storeGeneration')::bigint;
    if store_generation<>r.store_generation then raise exception 'matrix_denied'; end if;
    if r.session_operation is not null then
      if r.session_action<>p_input->>'action' then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
      return jsonb_build_object('schemaVersion',2,'sessionOperationId',r.session_operation,
        'action',r.session_action,'providerAllowed',false,
        'reader',atum_private.company_project_reader_projection(r),
        'companyId',r.company,'projectId',r.project,
        '_issuer',r.issuer,'_masUser',r.mas_user,'_sessionId',r.session_id);
    end if;
    if (p_input->>'action'='create' and r.session_state<>'creating')
      or (p_input->>'action'='rotate' and r.session_state<>'active') then raise exception 'matrix_denied'; end if;
    update atum_private.company_project_readers set
      session_state=case when p_input->>'action'='create' then 'creating' else 'rotating' end,
      session_operation=gen_random_uuid(),session_action=p_input->>'action'
      where executor=p_executor returning * into r;
    return jsonb_build_object('schemaVersion',2,'sessionOperationId',r.session_operation,
      'action',r.session_action,'providerAllowed',true,
      'reader',atum_private.company_project_reader_projection(r),
      'companyId',r.company,'projectId',r.project,
      '_issuer',r.issuer,'_masUser',r.mas_user,'_sessionId',r.session_id);
  elsif op='session-commit' then
    if (select count(*) from jsonb_object_keys(p_input))<>8
      or jsonb_typeof(p_input->'operationId')<>'string'
      or p_input->>'operationId' !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
      or jsonb_typeof(p_input->'sessionId')<>'string'
      or p_input->>'sessionId' !~ '^[A-Za-z0-9]{1,255}$'
      or jsonb_typeof(p_input->'expiresAt')<>'string'
      or jsonb_typeof(p_input->'storeGeneration')<>'number' then raise exception 'matrix_invalid'; end if;
    if (p_input->>'storeGeneration')::bigint<>r.store_generation then raise exception 'matrix_denied'; end if;
    if r.session_operation is null then
      if r.last_session_operation::text=p_input->>'operationId' and r.session_id=p_input->>'sessionId'
        and r.last_session_expires=(p_input->>'expiresAt')::timestamptz then
        return jsonb_build_object('schemaVersion',2,'committed',true,'sessionState','active');
      end if;
      if r.last_session_operation::text=p_input->>'operationId' then
        raise exception 'matrix_request_conflict' using errcode='PT409';
      end if;
      raise exception 'matrix_denied';
    end if;
    if p_input->>'operationId'<>r.session_operation::text
      or (p_input->>'expiresAt')::timestamptz<=now_at
      or (p_input->>'expiresAt')::timestamptz>now_at+interval '1 hour 5 seconds' then
      raise exception 'matrix_denied';
    end if;
    update atum_private.company_project_readers set session_state='active',
      session_id=p_input->>'sessionId',session_expires=(p_input->>'expiresAt')::timestamptz,
      last_session_operation=session_operation,last_session_expires=(p_input->>'expiresAt')::timestamptz,
      session_operation=null,session_action=null where executor=p_executor returning * into r;
    return jsonb_build_object('schemaVersion',2,'committed',true,'sessionState','active');
  elsif op='session-abandon' then
    if (select count(*) from jsonb_object_keys(p_input))<>4
      or jsonb_typeof(p_input->'operationId')<>'string'
      or p_input->>'operationId' !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
      or not p_input ?& array['sessionId','expiresAt'] then raise exception 'matrix_invalid'; end if;
    if p_input->'sessionId'<>'null'::jsonb and (jsonb_typeof(p_input->'sessionId')<>'string'
      or p_input->>'sessionId' !~ '^[A-Za-z0-9]{1,255}$') then raise exception 'matrix_invalid'; end if;
    if p_input->'expiresAt'<>'null'::jsonb and jsonb_typeof(p_input->'expiresAt')<>'string' then
      raise exception 'matrix_invalid';
    end if;
    if r.session_operation is null then
      if r.session_state='revoking' and r.last_session_operation::text=p_input->>'operationId' then
        return jsonb_build_object('schemaVersion',2,'abandoned',true,'sessionState','revoking');
      end if;
      if r.session_state='active' and r.last_session_operation::text=p_input->>'operationId'
        and r.session_id is not distinct from nullif(p_input->>'sessionId','')
        and p_input->'expiresAt'<>'null'::jsonb
        and r.last_session_expires=(p_input->>'expiresAt')::timestamptz then
        update atum_private.company_project_readers set session_state='revoking',
          trust='recovery_needed',lease_holder=null,lease_token=null,
          lease_acquired=null,lease_expires=null where executor=p_executor;
        return jsonb_build_object('schemaVersion',2,'abandoned',true,'sessionState','revoking');
      end if;
      raise exception 'matrix_denied';
    end if;
    if p_input->>'operationId'<>r.session_operation::text then raise exception 'matrix_denied'; end if;
    update atum_private.company_project_readers set session_state='revoking',trust='recovery_needed',
      last_session_operation=session_operation,session_operation=null,session_action=null,
      session_id=coalesce(nullif(p_input->>'sessionId',''),session_id),
      session_expires=case when p_input->'expiresAt'='null'::jsonb then session_expires
        else (p_input->>'expiresAt')::timestamptz end,
      lease_holder=null,lease_token=null,lease_acquired=null,lease_expires=null
      where executor=p_executor;
    return jsonb_build_object('schemaVersion',2,'abandoned',true,'sessionState','revoking');
  elsif op='session-revoked' then
    if (select count(*) from jsonb_object_keys(p_input))<>2
      or jsonb_typeof(p_input->'sessionId')<>'string'
      or p_input->>'sessionId' !~ '^[A-Za-z0-9]{1,255}$' then raise exception 'matrix_invalid'; end if;
    if r.session_state<>'revoking' or r.session_id is distinct from p_input->>'sessionId' then
      raise exception 'matrix_denied';
    end if;
    update atum_private.company_project_readers set session_state='revoked',
      session_operation=null,session_action=null,lease_holder=null,lease_token=null,
      lease_acquired=null,lease_expires=null where executor=p_executor;
    return jsonb_build_object('schemaVersion',2,'revoked',true,'sessionState','revoked');
  elsif op in ('custody-get','custody-put') then
    if jsonb_typeof(p_input->'storeGeneration')<>'number'
      or (p_input->>'storeGeneration')::bigint<>r.store_generation then raise exception 'matrix_denied'; end if;
    if op='custody-get' then
      if (select count(*) from jsonb_object_keys(p_input))<>5 then raise exception 'matrix_invalid'; end if;
    else
      if (select count(*) from jsonb_object_keys(p_input))<>7
        or jsonb_typeof(p_input->'expectedGeneration')<>'number'
        or jsonb_typeof(p_input->'sealed')<>'string'
        or length(p_input->>'sealed') not between 64 and 8192
        or p_input->>'sealed' !~ '^[A-Za-z0-9_-]+$' then raise exception 'matrix_invalid'; end if;
    end if;
    select * into c from atum_private.company_project_reader_custody
      where reader=r.executor and assignment_epoch=r.assignment_epoch for update;
    if op='custody-put' then
      if c.sealed is not null and c.sealed<>p_input->>'sealed' then
        raise exception 'matrix_request_conflict' using errcode='PT409';
      end if;
      if c.sealed is null and (p_input->>'expectedGeneration')::bigint<>0 then
        raise exception 'matrix_request_conflict' using errcode='PT409';
      end if;
      insert into atum_private.company_project_reader_custody(reader,assignment_epoch,generation,sealed)
        values(r.executor,r.assignment_epoch,1,p_input->>'sealed') on conflict do nothing;
      select * into c from atum_private.company_project_reader_custody
        where reader=r.executor and assignment_epoch=r.assignment_epoch;
      if r.session_state='active' and r.session_expires>now_at then
        update atum_private.company_project_readers set trust='active'
          where executor=p_executor returning * into r;
      end if;
    end if;
    return jsonb_build_object('schemaVersion',2,'executorId',r.executor,
      'assignmentEpoch',r.assignment_epoch,'storeGeneration',r.store_generation,
      'generation',coalesce(c.generation,0),'sealed',c.sealed);
  end if;
  raise exception 'matrix_invalid';
end $$;

create function atum_private.company_project_reader_drive_authority(
  p_reader_principal uuid,p_file uuid,p_token_digest text default null
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_project_readers; s atum_private.company_project_sources;
  ss atum_private.company_project_source_sets; w atum_private.company_workspaces;
  f atum_private.company_drive_files; room_id text;
begin
  select * into r from atum_private.company_project_readers
    where principal=p_reader_principal and assignment_state='active' for share;
  if not found or r.trust<>'active' or r.session_state<>'active'
    or r.session_expires<=clock_timestamp() or r.lease_expires<=clock_timestamp()
    or not exists(select 1 from atum_private.company_project_reader_custody custody
      where custody.reader=r.executor and custody.assignment_epoch=r.assignment_epoch) then
    raise exception 'matrix_denied';
  end if;
  select source.* into s from atum_private.company_project_sources source
    where source.company=r.company and source.project=r.project
      and source.kind='company_file' and source.file=p_file and source.state='active' for share;
  select * into ss from atum_private.company_project_source_sets
    where company=r.company and project=r.project for share;
  select * into w from atum_private.company_workspaces where principal=r.company for share;
  select * into f from atum_private.company_drive_files
    where id=p_file and company=r.company and channel=s.channel
      and revision=1 and state='published' for share;
  room_id:=atum_private.company_project_reader_ready_room(r.company,s.channel);
  if s.id is null or ss.company is null or w.principal is null or f.id is null or room_id is null
    or not exists(select 1 from atum_private.company_project_members pm
      join atum_private.company_memberships cm
        on cm.company=pm.company and cm.member=pm.member
      join atum.principals human on human.id=pm.member
      where pm.company=r.company and pm.project=r.project
        and cm.state='active' and human.kind='human' and human.state='active') then
    raise exception 'matrix_denied';
  end if;
  if p_token_digest is not null and not exists(
    select 1 from atum_private.company_project_reader_file_grants grant_row
      where grant_row.token_digest=p_token_digest and grant_row.reader=r.executor
        and grant_row.company=r.company and grant_row.project=r.project
        and grant_row.source=s.id and grant_row.file=f.id
        and grant_row.authority_generation=w.generation
        and grant_row.source_generation=ss.generation
        and grant_row.assignment_epoch=r.assignment_epoch
        and grant_row.lease_generation=r.lease_generation
        and grant_row.expires_at>clock_timestamp()
  ) then raise exception 'matrix_denied'; end if;
  return jsonb_build_object('companyId',r.company,'projectId',r.project,'sourceId',s.id,
    'authorityGeneration',w.generation,'sourceGeneration',ss.generation,
    'assignmentEpoch',r.assignment_epoch,'roomId',room_id,
    'file',atum_private.company_drive_file_ref(f));
end $$;

create function atum.company_project_reader_file_grant(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb,p_token_digest text
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_project_readers; authority jsonb; grant_value jsonb;
  holder uuid; token text; epoch bigint; source_id uuid; f atum_private.company_drive_files;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or octet_length(p_input::text)>4096
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k) is distinct from
      array['assignmentEpoch','authorityGeneration','companyId','holderId','leaseToken','operation',
        'projectId','schemaVersion','sourceGeneration','sourceId']
    or p_input->>'schemaVersion'<>'2' or p_input->>'operation'<>'observe_file'
    or p_input->>'companyId' !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or p_input->>'projectId' !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or p_input->>'sourceId' !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or p_input->>'holderId' !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or length(p_input->>'leaseToken') not between 32 and 512
    or p_input->>'leaseToken' !~ '^[A-Za-z0-9_-]+$'
    or jsonb_typeof(p_input->'authorityGeneration')<>'number'
    or jsonb_typeof(p_input->'sourceGeneration')<>'number'
    or jsonb_typeof(p_input->'assignmentEpoch')<>'number'
    or coalesce(p_token_digest,'') !~ '^[a-f0-9]{64}$' then raise exception 'matrix_invalid'; end if;
  holder:=(p_input->>'holderId')::uuid;token:=p_input->>'leaseToken';
  epoch:=(p_input->>'assignmentEpoch')::bigint;source_id:=(p_input->>'sourceId')::uuid;
  r:=atum_private.company_project_reader_assert_term(
    p_controller,p_credential_digest,p_executor,holder,token,epoch);
  authority:=atum_private.company_project_reader_drive_authority(r.principal,(
    select source.file from atum_private.company_project_sources source
      where source.company=r.company and source.project=r.project and source.id=source_id
  ));
  if authority->>'companyId'<>p_input->>'companyId'
    or authority->>'projectId'<>p_input->>'projectId'
    or authority->>'sourceId'<>p_input->>'sourceId'
    or (authority->>'authorityGeneration')::bigint<>(p_input->>'authorityGeneration')::bigint
    or (authority->>'sourceGeneration')::bigint<>(p_input->>'sourceGeneration')::bigint
    or (authority->>'assignmentEpoch')::bigint<>epoch then raise exception 'matrix_denied'; end if;
  select * into f from atum_private.company_drive_files
    where id=(authority#>>'{file,file_id}')::uuid for share;
  grant_value:=atum_private.company_drive_issue_file_grant(f.id,r.principal,'download',p_token_digest);
  insert into atum_private.company_project_reader_file_grants(
    token_digest,reader,company,project,source,file,authority_generation,
    source_generation,assignment_epoch,lease_generation,expires_at
  ) values(p_token_digest,r.executor,r.company,r.project,source_id,f.id,
    (authority->>'authorityGeneration')::bigint,(authority->>'sourceGeneration')::bigint,
    r.assignment_epoch,r.lease_generation,
    to_timestamp((grant_value->>'expiresAtMs')::numeric/1000));
  return jsonb_build_object('schemaVersion',2,'state','ready','sourceId',source_id,
    'file',authority->'file','downloadGrant',grant_value);
end $$;

create or replace function atum.company_drive_file_ingress_check(
  p_token_digest text,p_file uuid,p_operation text
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare g atum_private.company_drive_file_grants; f atum_private.company_drive_files;
  s atum_private.company_drive_spaces; authority jsonb;
begin
  if coalesce(p_token_digest,'') !~ '^[a-f0-9]{64}$'
    or coalesce(p_operation,'') not in ('upload','download') then raise exception 'matrix_invalid'; end if;
  select * into g from atum_private.company_drive_file_grants
    where token_digest=p_token_digest and file=p_file and operation=p_operation
      and expires_at>clock_timestamp() for update;
  if not found then raise exception 'matrix_denied'; end if;
  select * into f from atum_private.company_drive_files where id=p_file for update;
  if p_operation='download' and exists(select 1 from atum_private.company_project_readers r
      where r.principal=g.actor) then
    authority:=atum_private.company_project_reader_drive_authority(g.actor,f.id,p_token_digest);
  else
    authority:=atum_private.company_drive_authority(g.actor,f.company,f.channel,p_operation='upload');
  end if;
  select * into s from atum_private.company_drive_spaces where company=f.company and state='active'
    and reconciled_generation=desired_generation for share;
  if not found or s.space_id is null then raise exception 'matrix_unavailable' using errcode='PT503'; end if;
  if p_operation='upload' then
    if g.actor<>f.uploader or f.state not in ('reserved','writing','unknown') then raise exception 'matrix_denied'; end if;
    if f.state<>'writing' then update atum_private.company_drive_files
      set state='writing',updated_at=clock_timestamp() where id=f.id returning * into f; end if;
  elsif f.state<>'published' then raise exception 'matrix_denied'; end if;
  return jsonb_build_object(
    'schemaVersion',1,'operation',p_operation,'fileId',f.id,'revision',f.revision,
    'companyId',f.company,'channelId',f.channel,'roomId',authority->>'roomId',
    'spaceId',s.space_id,'rootResource',s.root_resource,
    'targetPath','Attachments/'||f.channel::text||'/'||f.id::text,
    'name',f.name,'contentType',f.content_type,'size',f.byte_size,'sha256',f.sha256,
    'resource',f.resource,'etag',f.etag
  );
end $$;

create function atum_private.company_project_reader_membership_plan(
  p_controller uuid,p_credential_digest text,p_company uuid,p_channel uuid
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare w atum_private.company_workspaces; ch atum_private.company_channels;
  room_id text; desired jsonb; excluded jsonb; needs boolean;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then
    raise exception 'matrix_denied';
  end if;
  perform 1 from atum_private.company_channel_manager m
    where m.singleton and m.controller=p_controller and m.assignment_state in ('active','draining');
  if not found then raise exception 'matrix_denied'; end if;
  select * into w from atum_private.company_workspaces where principal=p_company;
  select * into ch from atum_private.company_channels
    where company=p_company and id=p_channel;
  room_id:=atum_private.company_project_reader_ready_room(p_company,p_channel);
  if room_id is null then
    select cr.room into room_id
      from atum_private.company_channel_rooms cr
      join atum_private.company_channel_manager manager
        on manager.singleton and manager.controller=p_controller
          and manager.assignment_state in ('active','draining')
      where cr.company=p_company and cr.channel=p_channel and cr.room is not null
        and ch.state in ('active','archived');
  end if;
  if w.principal is null or ch.id is null or room_id is null then
    raise exception 'matrix_unavailable' using errcode='PT503';
  end if;
  select coalesce(jsonb_agg(jsonb_build_object('executorId',r.executor,
      'readerPrincipal',r.principal,'readerUserId',r.matrix_user,
      'assignmentEpoch',r.assignment_epoch) order by r.principal),'[]'::jsonb)
    into desired
    from atum_private.company_project_reader_memberships rm
    join atum_private.company_project_readers r on r.executor=rm.reader
    join atum_private.company_project_sources s
      on s.company=rm.company and s.project=rm.project and s.id=rm.source
    where rm.company=p_company and rm.channel=p_channel and rm.desired
      and r.assignment_state='active' and s.state='active';
  select coalesce(jsonb_agg(jsonb_build_object('executorId',r.executor,
      'readerPrincipal',r.principal,'readerUserId',r.matrix_user,
      'assignmentEpoch',r.assignment_epoch) order by r.principal),'[]'::jsonb)
    into excluded
    from atum_private.company_project_reader_memberships rm
    join atum_private.company_project_readers r on r.executor=rm.reader
    join atum_private.company_project_sources s
      on s.company=rm.company and s.project=rm.project and s.id=rm.source
    where rm.company=p_company and rm.channel=p_channel
      and rm.reconciled_desired=true
      and (not rm.desired or r.assignment_state<>'active' or s.state<>'active');
  if jsonb_array_length(desired)>100 or jsonb_array_length(excluded)>100 then
    raise exception 'matrix_unavailable' using errcode='PT503';
  end if;
  select exists(
    select 1
    from atum_private.company_project_reader_memberships rm
    join atum_private.company_project_readers r on r.executor=rm.reader
    join atum_private.company_project_sources s
      on s.company=rm.company and s.project=rm.project and s.id=rm.source
    join atum_private.company_project_source_sets ss
      on ss.company=rm.company and ss.project=rm.project
    where rm.company=p_company and rm.channel=p_channel and (
      (rm.desired and r.assignment_state='active' and s.state='active' and (
        rm.reconciled_desired is distinct from true
        or rm.reconciled_authority_generation<>w.generation
        or rm.reconciled_channel_generation<>ch.generation
        or rm.reconciled_source_generation<>ss.generation
        or rm.reconciled_assignment_epoch<>r.assignment_epoch
        or rm.reconciled_room is distinct from room_id
      )) or ((not rm.desired or r.assignment_state<>'active' or s.state<>'active')
        and rm.reconciled_desired is distinct from false)
    )
  ) into needs;
  return jsonb_build_object('companyId',p_company,'channelId',p_channel,
    'roomId',room_id,'companyGeneration',w.generation,
    'channelGeneration',ch.generation,'desiredReaders',desired,
    'excludedReaders',excluded,'needsReconcile',needs);
end $$;

create function atum.company_project_reader_membership_work(
  p_controller uuid,p_credential_digest text,p_after_company uuid default null,
  p_after_channel uuid default null
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare values_json jsonb; value_count integer; next_value jsonb;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    or (p_after_company is null)<>(p_after_channel is null) then raise exception 'matrix_denied'; end if;
  with channels as (
    select distinct rm.company,rm.channel
    from atum_private.company_project_reader_memberships rm
    join atum_private.company_project_readers r on r.executor=rm.reader
    where r.controller=p_controller
      and (p_after_company is null or (rm.company,rm.channel)>(p_after_company,p_after_channel))
  ), plans as (
    select c.company,c.channel,
      atum_private.company_project_reader_membership_plan(
        p_controller,p_credential_digest,c.company,c.channel
      ) value
    from channels c
  ), candidates as (
    select p.* from plans p where (p.value->>'needsReconcile')::boolean
    order by p.company,p.channel limit 101
  ), pending as (
    select p.*,row_number() over(order by p.company,p.channel) position
    from candidates p
  )
  select coalesce(jsonb_agg(p.value order by p.company,p.channel)
      filter(where p.position<=100),'[]'::jsonb),count(*),
    (jsonb_agg(jsonb_build_object('companyId',p.company,'channelId',p.channel)
      order by p.company,p.channel) filter(where p.position=100))->0
    into values_json,value_count,next_value from pending p;
  return jsonb_build_object('schemaVersion',2,'memberships',values_json,
    'nextCursor',case when value_count>100 then next_value else null end);
end $$;

create function atum.company_project_reader_channel_members(
  p_controller uuid,p_credential_digest text,p_company uuid,p_channel uuid
) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
  select atum_private.company_project_reader_membership_plan(
    p_controller,p_credential_digest,p_company,p_channel)
$$;

create function atum.company_project_reader_membership_reconciled(
  p_controller uuid,p_credential_digest text,p_input jsonb
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare m atum_private.company_channel_manager; plan jsonb; desired_ids jsonb;
  excluded_ids jsonb; company_id uuid; channel_id uuid; holder uuid; token text;
  epoch bigint; room_id text; witness text; authority_generation bigint;
  channel_generation bigint;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k) is distinct from
      array['channelGeneration','channelId','companyGeneration','companyId',
        'desiredReaderPrincipals','excludedReaderPrincipals','holderId','leaseToken',
        'managerAssignmentEpoch','operation','policyWitness','roomId','schemaVersion']
    or p_input->>'operation'<>'reconciled' or p_input->>'schemaVersion'<>'2'
    or p_input->>'companyId' !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or p_input->>'channelId' !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or p_input->>'holderId' !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or length(p_input->>'leaseToken') not between 32 and 512
    or p_input->>'leaseToken' !~ '^[A-Za-z0-9_-]+$'
    or p_input->>'roomId' !~ '^![!-9;-~]{1,255}:[!-~]{1,255}$'
    or p_input->>'policyWitness' !~ '^[a-f0-9]{64}$'
    or jsonb_typeof(p_input->'companyGeneration')<>'number'
    or jsonb_typeof(p_input->'channelGeneration')<>'number'
    or jsonb_typeof(p_input->'managerAssignmentEpoch')<>'number'
    or jsonb_typeof(p_input->'desiredReaderPrincipals')<>'array'
    or jsonb_typeof(p_input->'excludedReaderPrincipals')<>'array' then
    raise exception 'matrix_invalid';
  end if;
  company_id:=(p_input->>'companyId')::uuid; channel_id:=(p_input->>'channelId')::uuid;
  holder:=(p_input->>'holderId')::uuid; token:=p_input->>'leaseToken';
  epoch:=(p_input->>'managerAssignmentEpoch')::bigint;
  authority_generation:=(p_input->>'companyGeneration')::bigint;
  channel_generation:=(p_input->>'channelGeneration')::bigint;
  room_id:=p_input->>'roomId'; witness:=p_input->>'policyWitness';
  select * into m from atum_private.company_channel_manager where singleton;
  if not found then raise exception 'matrix_denied'; end if;
  perform atum_private.company_channel_manager_assert_term(
    p_controller,p_credential_digest,m.executor,holder,token,epoch);
  plan:=atum_private.company_project_reader_membership_plan(
    p_controller,p_credential_digest,company_id,channel_id);
  select coalesce(jsonb_agg(v->>'readerPrincipal' order by v->>'readerPrincipal'),'[]'::jsonb)
    into desired_ids from jsonb_array_elements(plan->'desiredReaders') v;
  select coalesce(jsonb_agg(v->>'readerPrincipal' order by v->>'readerPrincipal'),'[]'::jsonb)
    into excluded_ids from jsonb_array_elements(plan->'excludedReaders') v;
  if plan->>'roomId'<>room_id
    or (plan->>'companyGeneration')::bigint<>authority_generation
    or (plan->>'channelGeneration')::bigint<>channel_generation
    or p_input->'desiredReaderPrincipals'<>desired_ids
    or p_input->'excludedReaderPrincipals'<>excluded_ids then raise exception 'matrix_denied'; end if;
  update atum_private.company_project_reader_memberships rm set
    reconciled_desired=true,reconciled_authority_generation=authority_generation,
    reconciled_channel_generation=channel_generation,
    reconciled_source_generation=ss.generation,
    reconciled_assignment_epoch=r.assignment_epoch,reconciled_room=room_id,
    policy_witness=witness,updated_at=clock_timestamp()
    from atum_private.company_project_readers r,
      atum_private.company_project_source_sets ss,
      atum_private.company_project_sources s
    where rm.reader=r.executor and rm.source=s.id
      and ss.company=rm.company and ss.project=rm.project
      and rm.company=company_id and rm.channel=channel_id
      and rm.desired and r.assignment_state='active' and s.state='active';
  update atum_private.company_project_reader_memberships rm set
    reconciled_desired=false,reconciled_authority_generation=authority_generation,
    reconciled_channel_generation=channel_generation,
    reconciled_source_generation=ss.generation,
    reconciled_assignment_epoch=r.assignment_epoch,reconciled_room=room_id,
    policy_witness=witness,updated_at=clock_timestamp()
    from atum_private.company_project_readers r,
      atum_private.company_project_source_sets ss,
      atum_private.company_project_sources s
    where rm.reader=r.executor and rm.source=s.id
      and ss.company=rm.company and ss.project=rm.project
      and rm.company=company_id and rm.channel=channel_id
      and (not rm.desired or r.assignment_state<>'active' or s.state<>'active');
  return jsonb_build_object('schemaVersion',2,'reconciled',true,
    'companyId',company_id,'channelId',channel_id,'roomId',room_id);
end $$;

create function atum.company_project_reader_receipt_commit(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_project_readers; s atum_private.company_project_sources;
  ss atum_private.company_project_source_sets; w atum_private.company_workspaces;
  ch atum_private.company_channels; f atum_private.company_drive_files;
  rm atum_private.company_project_reader_memberships;
  prior atum_private.company_project_reader_receipts; keys text[];
  kind_name text; state_name text; gap text; observed timestamptz;
  holder uuid; token text; epoch bigint; expected text[]; room_id text;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or octet_length(p_input::text)>16384
    or p_input->>'schemaVersion'<>'2' or p_input->>'operation'<>'commit'
    or p_input->>'companyId' !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or p_input->>'projectId' !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or p_input->>'sourceId' !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or p_input->>'holderId' !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or length(p_input->>'leaseToken') not between 32 and 512
    or p_input->>'leaseToken' !~ '^[A-Za-z0-9_-]+$'
    or p_input->>'kind' not in ('channel','company_file')
    or p_input->>'state' not in ('live','paused','attention')
    or jsonb_typeof(p_input->'authorityGeneration')<>'number'
    or jsonb_typeof(p_input->'sourceGeneration')<>'number'
    or jsonb_typeof(p_input->'assignmentEpoch')<>'number'
    or jsonb_typeof(p_input->'observedAt')<>'string' then raise exception 'matrix_invalid'; end if;
  kind_name:=p_input->>'kind'; state_name:=p_input->>'state'; gap:=p_input->>'gapCode';
  expected:=case
    when state_name<>'live' then array['assignmentEpoch','authorityGeneration','companyId','gapCode','holderId',
      'kind','leaseToken','observedAt','operation','projectId','schemaVersion','sourceGeneration','sourceId','state']
    when kind_name='channel' then array['assignmentEpoch','authorityGeneration','companyId','holderId','kind',
      'leaseToken','observedAt','operation','policyWitness','projectId','roomId','schemaVersion',
      'sourceGeneration','sourceId','state','throughEventId']
    else array['assignmentEpoch','authorityGeneration','companyId','file','holderId','kind','leaseToken',
      'observedAt','operation','projectId','schemaVersion','sourceGeneration','sourceId','state'] end;
  select array_agg(k order by k) into keys from jsonb_object_keys(p_input) k;
  if keys is distinct from expected or state_name='live' and gap is not null
    or state_name<>'live' and gap not in ('assignment_unavailable','lease_contention','roster_unresolved',
      'backfill_pending','history_gap','join_changed','file_unavailable','receipt_pending','reader_unavailable') then
    raise exception 'matrix_invalid';
  end if;
  begin observed:=(p_input->>'observedAt')::timestamptz;
  exception when others then raise exception 'matrix_invalid'; end;
  if observed<'2020-01-01'::timestamptz or observed>clock_timestamp()+interval '5 minutes' then
    raise exception 'matrix_denied';
  end if;
  holder:=(p_input->>'holderId')::uuid; token:=p_input->>'leaseToken';
  epoch:=(p_input->>'assignmentEpoch')::bigint;
  r:=atum_private.company_project_reader_assert_term(
    p_controller,p_credential_digest,p_executor,holder,token,epoch);
  if state_name='live' and (r.trust<>'active' or r.session_state<>'active'
    or r.session_expires<=clock_timestamp()
    or not exists(select 1 from atum_private.company_project_reader_custody custody
      where custody.reader=r.executor and custody.assignment_epoch=r.assignment_epoch)) then
    raise exception 'matrix_denied';
  end if;
  if (r.company,r.project) is distinct from
    ((p_input->>'companyId')::uuid,(p_input->>'projectId')::uuid) then raise exception 'matrix_denied'; end if;
  select * into ss from atum_private.company_project_source_sets
    where company=r.company and project=r.project for share;
  select * into w from atum_private.company_workspaces where principal=r.company for share;
  select * into s from atum_private.company_project_sources
    where company=r.company and project=r.project and id=(p_input->>'sourceId')::uuid for share;
  if ss.company is null or w.principal is null or s.id is null or s.state<>'active'
    or s.kind<>kind_name or ss.generation<>(p_input->>'sourceGeneration')::bigint
    or w.generation<>(p_input->>'authorityGeneration')::bigint
    or not exists(select 1 from atum_private.company_project_members pm
      join atum_private.company_memberships cm
        on cm.company=pm.company and cm.member=pm.member
      join atum.principals h on h.id=pm.member
      where pm.company=r.company and pm.project=r.project
        and cm.state='active' and h.kind='human' and h.state='active') then
    raise exception 'matrix_denied';
  end if;
  if kind_name='channel' and state_name='live' then
    room_id:=atum_private.company_project_reader_ready_room(r.company,s.channel);
    select * into ch from atum_private.company_channels
      where company=r.company and id=s.channel for share;
    select * into rm from atum_private.company_project_reader_memberships
      where reader=r.executor and source=s.id for share;
    if room_id is null or p_input->>'roomId'<>room_id
      or length(p_input->>'throughEventId') not between 2 and 512
      or p_input->>'throughEventId' !~ '^\$[!-~]+$'
      or p_input->>'policyWitness' !~ '^[a-f0-9]{64}$'
      or rm.reader is null or rm.reconciled_desired is distinct from true
      or rm.reconciled_authority_generation<>w.generation
      or rm.reconciled_channel_generation<>ch.generation
      or rm.reconciled_source_generation<>ss.generation
      or rm.reconciled_assignment_epoch<>r.assignment_epoch
      or rm.reconciled_room is distinct from room_id
      or rm.policy_witness is distinct from p_input->>'policyWitness' then raise exception 'matrix_denied'; end if;
  elsif kind_name='company_file' and state_name='live' then
    if jsonb_typeof(p_input->'file')<>'object' then raise exception 'matrix_invalid'; end if;
    select * into f from atum_private.company_drive_files
      where company=r.company and id=s.file for share;
    if f.id is null or f.state<>'published' or f.revision<>1
      or p_input->'file'<>atum_private.company_drive_file_ref(f) then raise exception 'matrix_denied'; end if;
  end if;
  select * into prior from atum_private.company_project_reader_receipts
    where company=r.company and project=r.project and source=s.id for update;
  if found and prior.observed_at>observed then raise exception 'matrix_conflict' using errcode='PT409'; end if;
  if found and prior.observed_at=observed and prior.input<>p_input then
    raise exception 'matrix_request_conflict' using errcode='PT409';
  end if;
  insert into atum_private.company_project_reader_receipts(
    company,project,source,reader,kind,state,gap_code,authority_generation,
    source_generation,assignment_epoch,room,through_event,file,file_revision,
    file_sha256,file_size,policy_witness,observed_at,input
  ) values(r.company,r.project,s.id,r.executor,kind_name,state_name,gap,
    w.generation,ss.generation,r.assignment_epoch,
    case when kind_name='channel' and state_name='live' then p_input->>'roomId' end,
    case when kind_name='channel' and state_name='live' then p_input->>'throughEventId' end,
    case when kind_name='company_file' and state_name='live' then s.file end,
    case when kind_name='company_file' and state_name='live' then 1 end,
    case when kind_name='company_file' and state_name='live' then p_input#>>'{file,sha256}' end,
    case when kind_name='company_file' and state_name='live' then (p_input#>>'{file,size}')::integer end,
    case when kind_name='channel' and state_name='live' then p_input->>'policyWitness' end,
    observed,p_input)
  on conflict (company,project,source) do update set
    reader=excluded.reader,kind=excluded.kind,state=excluded.state,gap_code=excluded.gap_code,
    authority_generation=excluded.authority_generation,source_generation=excluded.source_generation,
    assignment_epoch=excluded.assignment_epoch,room=excluded.room,through_event=excluded.through_event,
    file=excluded.file,file_revision=excluded.file_revision,file_sha256=excluded.file_sha256,
    file_size=excluded.file_size,policy_witness=excluded.policy_witness,
    observed_at=excluded.observed_at,input=excluded.input,updated_at=clock_timestamp();
  return jsonb_build_object('schemaVersion',2,'recorded',true,'sourceId',s.id,
    'lastIngestedAt',observed);
end $$;

revoke all on function atum_private.company_project_reader_human_guard(),
  atum_private.company_project_reader_agent_guard(),
  atum_private.company_project_reader_manager_guard(),
  atum_private.company_project_reader_identity_guard(),
  atum_private.company_project_reader_membership_sync(),
  atum_private.company_project_reader_ready_room(uuid,uuid),
  atum_private.company_project_reader_receipt_current(uuid,uuid,bigint,bigint,bigint),
  atum_private.company_project_reader_projection(atum_private.company_project_readers),
  atum_private.company_project_reader_work_item(atum_private.company_project_readers),
  atum_private.company_project_reader_assert_term(uuid,text,uuid,uuid,text,bigint),
  atum_private.company_project_reader_drive_authority(uuid,uuid,text),
  atum_private.company_project_reader_status_document(uuid,uuid,uuid),
  atum_private.company_project_reader_membership_plan(uuid,text,uuid,uuid),
  atum.company_project_reader_assign(uuid,text,uuid,uuid,text,text,text),
  atum.company_project_reader_controller(uuid,text,uuid,jsonb),
  atum.company_project_reader_work(uuid,text,uuid,uuid),
  atum.company_project_reader_status_read(uuid,uuid,uuid),
  atum.company_project_reader_membership_work(uuid,text,uuid,uuid),
  atum.company_project_reader_channel_members(uuid,text,uuid,uuid),
  atum.company_project_reader_membership_reconciled(uuid,text,jsonb),
  atum.company_project_reader_receipt_commit(uuid,text,uuid,jsonb),
  atum.company_project_reader_file_grant(uuid,text,uuid,jsonb,text)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

grant execute on function atum.company_project_reader_assign(uuid,text,uuid,uuid,text,text,text),
  atum.company_project_reader_controller(uuid,text,uuid,jsonb),
  atum.company_project_reader_work(uuid,text,uuid,uuid),
  atum.company_project_reader_status_read(uuid,uuid,uuid),
  atum.company_project_reader_membership_work(uuid,text,uuid,uuid),
  atum.company_project_reader_channel_members(uuid,text,uuid,uuid),
  atum.company_project_reader_membership_reconciled(uuid,text,jsonb),
  atum.company_project_reader_receipt_commit(uuid,text,uuid,jsonb),
  atum.company_project_reader_file_grant(uuid,text,uuid,jsonb,text)
  to service_role;

commit;
