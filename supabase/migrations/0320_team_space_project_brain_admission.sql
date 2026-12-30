-- 0320: held Team Space project-reader authority repair.
--
-- 0231/0232 remain byte-identical historical migrations. This forward repair
-- aligns their admission, publication, v2 file and freshness predicates with
-- the frozen board-derived atum.company-project-brain/4 wire.
begin;
set local lock_timeout='10s';

do $guard$ begin
  if to_regclass('atum_private.company_project_source_publications') is not null
    or to_regprocedure('atum.company_project_reader_work_v4(uuid,text,uuid,uuid)') is not null
  then raise exception '0320 apply refused: already applied or partial 0320 state'; end if;
  if to_regclass('atum_private.company_project_sources') is null
    or to_regclass('atum_private.company_project_reader_receipts') is null
    or to_regclass('atum_private.company_project_brief_sets') is null
    or to_regclass('atum_private.company_channel_admissions') is null
    or to_regclass('atum_private.company_drive_files_v12') is null
    or to_regprocedure('atum_private.company_channel_expected_members(uuid,uuid)') is null
    or to_regprocedure('atum_private.company_channel_expected_exclusions(uuid,uuid)') is null
  then raise exception '0320 refused: apply 0231, 0232, 0278 and 0279 first'; end if;
end $guard$;

alter table atum_private.company_project_sources
  add column source_epoch bigint not null default 1
    check(source_epoch between 1 and 9007199254740991),
  add column publication_generation bigint not null default 1
    check(publication_generation between 1 and 9007199254740991),
  add column file_ref_version smallint not null default 1
    check(file_ref_version in (1,2)),
  add column file_v12 uuid references atum_private.company_drive_files_v12(id);

do $drop_old_kind_check$ declare v_name text; begin
  select conname into v_name from pg_constraint
    where conrelid='atum_private.company_project_sources'::regclass and contype='c'
      and pg_get_constraintdef(oid) like '%kind = ''channel''%file IS NULL%file_revision IS NULL%'
    order by conname limit 1;
  if v_name is null then raise exception '0320 refused: source kind constraint changed'; end if;
  execute format('alter table atum_private.company_project_sources drop constraint %I',v_name);
end $drop_old_kind_check$;
alter table atum_private.company_project_sources
  add constraint company_project_sources_ref_v4_check check(
    (kind='channel' and file is null and file_v12 is null and file_revision is null)
    or (kind='company_file' and file_ref_version=1 and file is not null
      and file_v12 is null and file_revision=1)
    or (kind='company_file' and file_ref_version=2 and file is null
      and file_v12 is not null and file_revision=1));
create unique index company_project_sources_file_v12_identity_idx
  on atum_private.company_project_sources(company,project,file_v12,file_revision)
  where kind='company_file' and file_ref_version=2;

create table atum_private.company_project_source_publications(
  company uuid not null,
  project uuid not null,
  source uuid not null,
  source_epoch bigint not null check(source_epoch between 1 and 9007199254740991),
  publication_generation bigint not null check(publication_generation between 1 and 9007199254740991),
  state text not null check(state in ('active','revoked')),
  origin_audience jsonb not null,
  audience_digest text not null check(audience_digest~'^[a-f0-9]{64}$'),
  changed_at timestamptz not null default clock_timestamp(),
  primary key(company,project,source,source_epoch),
  foreign key(company,project,source)
    references atum_private.company_project_sources(company,project,id)
);
alter table atum_private.company_project_source_publications enable row level security;
revoke all on atum_private.company_project_source_publications
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

alter table atum_private.company_project_reader_receipts
  add column schema_version smallint not null default 2 check(schema_version in (2,4)),
  add column source_epoch bigint not null default 1
    check(source_epoch between 1 and 9007199254740991),
  add column publication_generation bigint not null default 1
    check(publication_generation between 1 and 9007199254740991),
  add column file_ref_version smallint not null default 1 check(file_ref_version in (1,2)),
  add column file_v12 uuid references atum_private.company_drive_files_v12(id),
  add column checkpoint_valid_until timestamptz,
  add column observed_stream_position bigint check(observed_stream_position between 0 and 9007199254740991),
  add column facts_stream_position bigint check(facts_stream_position between 0 and 9007199254740991),
  add constraint company_project_reader_receipt_v4_checkpoint_check check(
    schema_version=2 or checkpoint_valid_until is not null),
  add constraint company_project_reader_receipt_v4_position_check check(
    schema_version=2 or kind='company_file' and observed_stream_position is null and facts_stream_position is null
      or kind='channel' and observed_stream_position is not null
        and facts_stream_position>=observed_stream_position);
do $drop_old_receipt_kind_check$ declare v_name text; begin
  select conname into v_name from pg_constraint
    where conrelid='atum_private.company_project_reader_receipts'::regclass and contype='c'
      and pg_get_constraintdef(oid) like '%kind = ''channel''%through_event%company_file%file_revision%'
    order by conname limit 1;
  if v_name is null then raise exception '0320 refused: receipt kind constraint changed'; end if;
  execute format('alter table atum_private.company_project_reader_receipts drop constraint %I',v_name);
end $drop_old_receipt_kind_check$;
alter table atum_private.company_project_reader_receipts
  add constraint company_project_reader_receipt_ref_v4_check check(
    (kind='channel' and (state<>'live' or room is not null and through_event is not null
        and policy_witness is not null) and file is null and file_v12 is null
        and file_revision is null and file_sha256 is null and file_size is null)
    or (kind='company_file' and room is null and through_event is null and policy_witness is null
      and (state<>'live' or file_ref_version=1 and file is not null and file_v12 is null
          and file_revision=1 and file_sha256 is not null and file_size is not null
        or file_ref_version=2 and file is null and file_v12 is not null
          and file_revision=1 and file_sha256 is not null and file_size is not null)));

create table atum_private.company_project_reader_file_grants_v12(
  grant_id uuid primary key references atum_private.company_drive_file_download_grants_v12(id) on delete cascade,
  reader uuid not null references atum_private.company_project_readers(executor),
  company uuid not null,
  project uuid not null,
  source uuid not null,
  file uuid not null references atum_private.company_drive_files_v12(id),
  source_epoch bigint not null check(source_epoch between 1 and 9007199254740991),
  publication_generation bigint not null check(publication_generation between 1 and 9007199254740991),
  authority_generation bigint not null check(authority_generation between 1 and 9007199254740991),
  source_generation bigint not null check(source_generation between 1 and 9007199254740991),
  assignment_epoch bigint not null check(assignment_epoch between 1 and 9007199254740991),
  lease_generation bigint not null check(lease_generation between 1 and 9007199254740991),
  expires_at timestamptz not null,
  foreign key(company,project,source)
    references atum_private.company_project_sources(company,project,id)
);
alter table atum_private.company_project_reader_file_grants_v12 enable row level security;
revoke all on atum_private.company_project_reader_file_grants_v12
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum_private.company_project_channel_publishable(
  p_company uuid,p_project uuid,p_channel uuid
) returns boolean
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select exists(select 1 from atum_private.company_projects p
      join atum_private.company_channels c on c.company=p.company and c.id=p_channel
      where p.company=p_company and p.id=p_project and c.project=p.id
        and c.state in ('active','archived'))
    and exists(select 1 from atum_private.company_project_members pm
      join atum_private.company_memberships cm
        on cm.company=pm.company and cm.member=pm.member and cm.state='active'
      join atum.principals h on h.id=pm.member and h.kind='human' and h.state='active'
      where pm.company=p_company and pm.project=p_project)
    and atum_private.company_project_reader_ready_room(p_company,p_channel) is not null
    and not exists(
      select 1 from atum_private.company_project_members pm
      join atum_private.company_memberships cm
        on cm.company=pm.company and cm.member=pm.member and cm.state='active'
      join atum.principals h on h.id=pm.member and h.kind='human' and h.state='active'
      where pm.company=p_company and pm.project=p_project
        and not exists(select 1 from atum_private.company_channel_admissions a
          where a.company=pm.company and a.channel=p_channel and a.member=pm.member
            and a.membership_epoch=cm.admission_epoch and a.state='active'))
$$;

create function atum_private.company_project_publication_digest(
  p_company uuid,p_project uuid,p_channel uuid
) returns text
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select encode(extensions.digest(convert_to(
    'atum.company-project-publication/1'||chr(10)||
    'company='||p_company::text||chr(10)||'project='||p_project::text||chr(10)||
    'channel='||p_channel::text||chr(10)||coalesce(string_agg(
      'member='||mr.member_ref||':'||cm.admission_epoch::text||':'||a.generation::text||chr(10),
      '' order by pm.member),''),'UTF8'),'sha256'),'hex')
  from atum_private.company_project_members pm
  join atum_private.company_memberships cm
    on cm.company=pm.company and cm.member=pm.member and cm.state='active'
  join atum.principals h on h.id=pm.member and h.kind='human' and h.state='active'
  join atum_private.company_member_refs mr on mr.company=pm.company and mr.member=pm.member
  join atum_private.company_channel_admissions a
    on a.company=pm.company and a.channel=p_channel and a.member=pm.member
      and a.membership_epoch=cm.admission_epoch and a.state='active'
  where pm.company=p_company and pm.project=p_project
$$;

create function atum_private.company_project_source_ref_v4(
  s atum_private.company_project_sources
) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare f1 atum_private.company_drive_files; f2 atum_private.company_drive_files_v12;
begin
  if s.kind='channel' then
    return jsonb_build_object('kind','channel','sourceId',s.id,'channelId',s.channel,
      'sourceEpoch',s.source_epoch,'publicationGeneration',s.publication_generation);
  elsif s.file_ref_version=1 then
    select * into f1 from atum_private.company_drive_files where id=s.file;
    if not found then return null; end if;
    return jsonb_build_object('kind','company_file','sourceId',s.id,'channelId',s.channel,
      'sourceEpoch',s.source_epoch,'publicationGeneration',s.publication_generation,
      'file',atum_private.company_drive_file_ref(f1));
  end if;
  select * into f2 from atum_private.company_drive_files_v12 where id=s.file_v12;
  if not found then return null; end if;
  return jsonb_build_object('kind','company_file','sourceId',s.id,'channelId',s.channel,
    'sourceEpoch',s.source_epoch,'publicationGeneration',s.publication_generation,
    'file',atum_private.company_drive_file_ref_v12(f2));
end $$;

create function atum_private.company_project_sources_seed(
  p_company uuid,p_project uuid
) returns void language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_generation bigint; c atum_private.company_channels;
  f1 atum_private.company_drive_files; f2 atum_private.company_drive_files_v12;
begin
  insert into atum_private.company_project_source_sets(company,project)
    values(p_company,p_project) on conflict do nothing;
  select generation into v_generation from atum_private.company_project_source_sets
    where company=p_company and project=p_project for update;
  if not exists(select 1 from atum_private.company_project_sources
      where company=p_company and project=p_project and kind='channel' and state='active') then
    select ch.* into c from atum_private.company_channels ch
      where ch.company=p_company and ch.project=p_project and ch.visibility='public'
        and ch.state='active'
        and atum_private.company_project_channel_publishable(p_company,p_project,ch.id)
        and not exists(select 1 from atum_private.company_project_sources old
          where old.company=p_company and old.project=p_project and old.kind='channel' and old.channel=ch.id)
      order by ch.created_at,ch.id limit 1;
    if found then
      v_generation:=v_generation+1;
      insert into atum_private.company_project_sources(
        company,project,kind,channel,enrolled_by,generation,source_epoch,publication_generation,file_ref_version
      ) values(p_company,p_project,'channel',c.id,p_company,v_generation,1,1,1);
      update atum_private.company_project_source_sets set generation=v_generation,updated_at=clock_timestamp()
        where company=p_company and project=p_project;
    end if;
  end if;
  if not exists(select 1 from atum_private.company_project_sources
      where company=p_company and project=p_project and kind='company_file' and state='active') then
    select f.* into f1 from atum_private.company_drive_files f
      join atum_private.company_channels ch on ch.company=f.company and ch.id=f.channel
      where f.company=p_company and ch.project=p_project and f.state='published' and f.revision=1
        and atum_private.company_project_channel_publishable(p_company,p_project,f.channel)
        and not exists(select 1 from atum_private.company_project_sources old
          where old.company=p_company and old.project=p_project and old.kind='company_file'
            and old.file_ref_version=1 and old.file=f.id)
      order by f.published_at,f.id limit 1;
    if found then
      v_generation:=v_generation+1;
      insert into atum_private.company_project_sources(
        company,project,kind,channel,file,file_revision,enrolled_by,generation,
        source_epoch,publication_generation,file_ref_version
      ) values(p_company,p_project,'company_file',f1.channel,f1.id,1,p_company,v_generation,1,1,1);
      update atum_private.company_project_source_sets set generation=v_generation,updated_at=clock_timestamp()
        where company=p_company and project=p_project;
    else
      select f.* into f2 from atum_private.company_drive_files_v12 f
        join atum_private.company_channels ch on ch.company=f.company and ch.id=f.audience_target
        where f.company=p_company and f.audience_kind='channel' and ch.project=p_project
          and f.state='ready' and f.revision=1
          and atum_private.company_project_channel_publishable(p_company,p_project,f.audience_target)
          and not exists(select 1 from atum_private.company_project_sources old
            where old.company=p_company and old.project=p_project and old.kind='company_file'
              and old.file_ref_version=2 and old.file_v12=f.id)
        order by f.ready_at,f.id limit 1;
      if found then
        v_generation:=v_generation+1;
        insert into atum_private.company_project_sources(
          company,project,kind,channel,file_v12,file_revision,enrolled_by,generation,
          source_epoch,publication_generation,file_ref_version
        ) values(p_company,p_project,'company_file',f2.audience_target,f2.id,1,p_company,v_generation,1,1,2);
        update atum_private.company_project_source_sets set generation=v_generation,updated_at=clock_timestamp()
          where company=p_company and project=p_project;
      end if;
    end if;
  end if;
  perform atum_private.company_project_source_publication_refresh(p_company,p_project);
end $$;

create function atum_private.company_project_source_current(p_source uuid)
returns boolean language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select exists(select 1 from atum_private.company_project_sources s
    join atum_private.company_project_source_publications p
      on p.company=s.company and p.project=s.project and p.source=s.id and p.source_epoch=s.source_epoch
    where s.id=p_source and s.state='active' and p.state='active'
      and p.publication_generation=s.publication_generation
      and atum_private.company_project_channel_publishable(s.company,s.project,s.channel)
      and (s.kind='channel'
        or s.file_ref_version=1 and exists(select 1 from atum_private.company_drive_files f
          where f.id=s.file and f.company=s.company and f.channel=s.channel
            and f.state='published' and f.revision=1)
        or s.file_ref_version=2 and exists(select 1 from atum_private.company_drive_files_v12 f
          where f.id=s.file_v12 and f.company=s.company and f.audience_kind='channel'
            and f.audience_target=s.channel and f.state='ready' and f.revision=1))
  )
$$;

create function atum_private.company_project_source_publication_refresh(
  p_company uuid,p_project uuid
) returns void language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare s atum_private.company_project_sources; v_digest text; v_active boolean;
  p atum_private.company_project_source_publications;
begin
  for s in select * from atum_private.company_project_sources
      where company=p_company and project=p_project order by enrolled_at,id for update loop
    v_active:=s.state='active' and atum_private.company_project_channel_publishable(s.company,s.project,s.channel);
    v_digest:=coalesce(atum_private.company_project_publication_digest(s.company,s.project,s.channel),repeat('0',64));
    select * into p from atum_private.company_project_source_publications
      where company=s.company and project=s.project and source=s.id and source_epoch=s.source_epoch for update;
    if not found then
      insert into atum_private.company_project_source_publications(
        company,project,source,source_epoch,publication_generation,state,origin_audience,audience_digest
      ) values(s.company,s.project,s.id,s.source_epoch,s.publication_generation,
        case when v_active then 'active' else 'revoked' end,
        jsonb_build_object('kind','channel','channelId',s.channel,'historyScope','shared'),v_digest);
    elsif p.audience_digest<>v_digest or (p.state='active')<>v_active then
      if s.publication_generation>=9007199254740991 then
        raise exception 'matrix_limit' using errcode='PT429';
      end if;
      update atum_private.company_project_sources set
        publication_generation=publication_generation+1 where id=s.id
        returning * into s;
      update atum_private.company_project_source_publications set
        publication_generation=s.publication_generation,
        state=case when v_active then 'active' else 'revoked' end,
        origin_audience=jsonb_build_object('kind','channel','channelId',s.channel,'historyScope','shared'),
        audience_digest=v_digest,changed_at=clock_timestamp()
        where company=s.company and project=s.project and source=s.id and source_epoch=s.source_epoch;
    end if;
  end loop;
end $$;

create function atum_private.company_project_source_publication_sync() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform atum_private.company_project_source_publication_refresh(new.company,new.project);
  return new;
end $$;
create trigger company_project_source_publication_sync
after insert or update of state,channel,file,file_v12,file_ref_version
on atum_private.company_project_sources for each row
execute function atum_private.company_project_source_publication_sync();

insert into atum_private.company_project_source_sets(company,project)
select company,id from atum_private.company_projects on conflict do nothing;

create function atum_private.company_project_source_guard_v4() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare f2 atum_private.company_drive_files_v12;
begin
  if new.kind='company_file' and new.file_ref_version=2 then
    select * into f2 from atum_private.company_drive_files_v12 where id=new.file_v12;
    if not found or f2.company<>new.company or f2.audience_kind<>'channel'
      or f2.audience_target<>new.channel or f2.state<>'ready' or f2.revision<>1 then
      raise exception 'matrix_denied'; end if;
  end if;
  if new.state='active' and not atum_private.company_project_channel_publishable(
      new.company,new.project,new.channel) then raise exception 'matrix_denied'; end if;
  return new;
end $$;
create trigger company_project_source_guard_v4
before insert or update of state,channel,file,file_v12,file_ref_version
on atum_private.company_project_sources for each row
execute function atum_private.company_project_source_guard_v4();

-- Existing held rows are retained but fail closed until their publication
-- audience is current. No source title or count is needed to express that.
insert into atum_private.company_project_source_publications(
  company,project,source,source_epoch,publication_generation,state,origin_audience,audience_digest
)
select s.company,s.project,s.id,s.source_epoch,s.publication_generation,
  case when s.state='active' and atum_private.company_project_channel_publishable(s.company,s.project,s.channel)
    then 'active' else 'revoked' end,
  jsonb_build_object('kind','channel','channelId',s.channel,'historyScope','shared'),
  coalesce(atum_private.company_project_publication_digest(s.company,s.project,s.channel),repeat('0',64))
from atum_private.company_project_sources s
on conflict(company,project,source,source_epoch) do nothing;

create or replace function atum_private.company_project_reader_ready_room(
  p_company uuid,p_channel uuid
) returns text
language sql security definer set search_path=pg_catalog,pg_temp stable as $$
  select cr.room
  from atum_private.company_channel_rooms cr
  join atum_private.company_channels ch on ch.company=cr.company and ch.id=cr.channel
  join atum_private.company_workspaces w on w.principal=ch.company
  join atum_private.company_channel_manager m on m.singleton and m.assignment_state='active'
  where cr.company=p_company and cr.channel=p_channel
    and cr.room is not null and cr.policy_witness is not null
    and ch.state in ('active','archived')
    and cr.reconciled_authority_generation=w.generation
    and cr.reconciled_channel_generation=ch.generation
    and cr.reconciled_manager_epoch=m.assignment_epoch
    and cr.reconciled_channel_state=ch.state
    and cr.reconciled_members=atum_private.company_channel_expected_members(p_company,p_channel)
    and cr.reconciled_exclusions=atum_private.company_channel_expected_exclusions(p_company,p_channel)
$$;

do $seed_existing_projects$ declare p record; begin
  for p in select company,id from atum_private.company_projects order by company,id loop
    perform atum_private.company_project_sources_seed(p.company,p.id);
  end loop;
end $seed_existing_projects$;

create or replace function atum_private.company_project_reader_receipt_current(
  p_reader uuid,p_source uuid,p_authority_generation bigint,
  p_source_generation bigint,p_assignment_epoch bigint
) returns boolean
language sql security definer set search_path=pg_catalog,pg_temp stable as $$
  select exists(
    select 1 from atum_private.company_project_reader_receipts x
    join atum_private.company_project_sources s
      on s.company=x.company and s.project=x.project and s.id=x.source
    join atum_private.company_project_readers r on r.executor=x.reader
    left join atum_private.company_drive_files f1 on f1.id=s.file
    left join atum_private.company_drive_files_v12 f2 on f2.id=s.file_v12
    left join atum_private.company_channels ch on ch.company=s.company and ch.id=s.channel
    left join atum_private.company_project_reader_memberships rm
      on rm.reader=r.executor and rm.source=s.id
    where x.reader=p_reader and x.source=p_source
      and s.state='active'
      and exists(select 1 from atum_private.company_project_source_publications publication
        where publication.company=s.company and publication.project=s.project
          and publication.source=s.id and publication.source_epoch=s.source_epoch
          and publication.publication_generation=s.publication_generation
          and publication.state='active')
      and atum_private.company_project_channel_publishable(s.company,s.project,s.channel)
      and r.assignment_state in ('active','draining')
      and x.authority_generation=p_authority_generation
      and x.source_generation=p_source_generation
      and x.assignment_epoch=p_assignment_epoch
      and x.source_epoch=s.source_epoch
      and x.publication_generation=s.publication_generation
      and x.observed_at>=clock_timestamp()-interval '5 minutes'
      and (x.schema_version=2 or x.checkpoint_valid_until>clock_timestamp())
      and (x.state<>'live' or (
        r.trust='active' and r.session_state='active' and r.session_expires>clock_timestamp()
        and r.lease_expires>clock_timestamp()
        and exists(select 1 from atum_private.company_project_reader_custody custody
          where custody.reader=r.executor and custody.assignment_epoch=r.assignment_epoch)
        and ((s.kind='company_file' and (
              s.file_ref_version=1 and f1.state='published' and f1.revision=1
                and x.file=f1.id and x.file_sha256=f1.sha256 and x.file_size=f1.byte_size
              or s.file_ref_version=2 and f2.state='ready' and f2.revision=1
                and x.file_v12=f2.id and x.file_sha256=f2.sha256 and x.file_size=f2.byte_size))
          or (s.kind='channel'
            and x.room=atum_private.company_project_reader_ready_room(s.company,s.channel)
            and rm.reconciled_desired=true
            and rm.reconciled_authority_generation=p_authority_generation
            and rm.reconciled_channel_generation=ch.generation
            and rm.reconciled_source_generation=p_source_generation
            and rm.reconciled_assignment_epoch=p_assignment_epoch
            and rm.reconciled_room=x.room and rm.policy_witness=x.policy_witness
            and (x.schema_version=2 or x.facts_stream_position>=x.observed_stream_position)))))
  )
$$;

alter function atum_private.company_project_sources_document(uuid,uuid,uuid)
  rename to company_project_sources_document_pre_0320;
create function atum_private.company_project_sources_document(
  p_actor uuid,p_company uuid,p_project uuid
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_doc jsonb;v_sources jsonb;v_channels jsonb;v_files jsonb;
  v_authority jsonb;v_generation bigint;v_visible integer;
begin
  v_authority:=atum_private.company_project_source_authority(p_actor,p_company,p_project,false);
  v_doc:=atum_private.company_project_sources_document_pre_0320(p_actor,p_company,p_project);
  select generation into v_generation from atum_private.company_project_source_sets
    where company=p_company and project=p_project;
  select coalesce(jsonb_agg(e order by e->>'channelId'),'[]'::jsonb) into v_channels
    from jsonb_array_elements(v_doc->'eligibleChannels') e
    where atum_private.company_channel_audience(p_actor,p_company,(e->>'channelId')::uuid)
      and atum_private.company_project_channel_publishable(p_company,p_project,(e->>'channelId')::uuid);
  select coalesce(jsonb_agg(e order by e->>'publishedAt',e#>>'{file,file_id}'),'[]'::jsonb) into v_files
    from jsonb_array_elements(v_doc->'eligibleFiles') e
    where atum_private.company_channel_audience(p_actor,p_company,(e->>'channelId')::uuid)
      and atum_private.company_project_channel_publishable(p_company,p_project,(e->>'channelId')::uuid);
  select coalesce(jsonb_agg(e order by ordinal),'[]'::jsonb),count(*)
    into v_sources,v_visible
    from jsonb_array_elements(v_doc->'sources') with ordinality source_value(e,ordinal)
    join atum_private.company_project_sources s on s.id=(e->>'id')::uuid
    where s.file_ref_version=1
      and atum_private.company_channel_audience(p_actor,p_company,s.channel)
      and (s.state='withdrawn' or atum_private.company_project_source_current(s.id));
  return jsonb_build_object('schemaVersion',1,'companyId',p_company,'projectId',p_project,
    'authorityGeneration',(v_authority->>'authorityGeneration')::bigint,
    'sourceGeneration',coalesce(v_generation,0),'eligibleChannels',v_channels,
    'eligibleFiles',v_files,'sources',v_sources,'coverage',jsonb_build_object(
      'state',case when exists(select 1 from atum_private.company_project_sources s
        where s.company=p_company and s.project=p_project
          and atum_private.company_project_source_current(s.id)) then 'pending' else 'empty' end));
end $$;
create or replace function atum.company_project_sources_read(
  p_actor uuid,p_company uuid,p_project uuid
) returns jsonb language sql security definer set search_path=pg_catalog,pg_temp as $$
  select atum_private.company_project_sources_document(p_actor,p_company,p_project)
$$;
alter function atum.company_project_sources_command(uuid,uuid,uuid,jsonb)
  rename to company_project_sources_command_pre_0320;
create function atum.company_project_sources_command(
  p_actor uuid,p_company uuid,p_project uuid,p_input jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform atum.company_project_sources_command_pre_0320(p_actor,p_company,p_project,p_input);
  return atum_private.company_project_sources_document(p_actor,p_company,p_project);
end $$;

alter function atum_private.company_project_reader_status_document(uuid,uuid,uuid)
  rename to company_project_reader_status_document_pre_0320;
create function atum_private.company_project_reader_status_document(
  p_actor uuid,p_company uuid,p_project uuid
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_doc jsonb;v_sources jsonb;v_state text;
begin
  perform atum_private.company_project_source_authority(p_actor,p_company,p_project,false);
  v_doc:=atum_private.company_project_reader_status_document_pre_0320(p_actor,p_company,p_project);
  select coalesce(jsonb_agg(e order by ordinal),'[]'::jsonb) into v_sources
    from jsonb_array_elements(v_doc->'sources') with ordinality source_value(e,ordinal)
    join atum_private.company_project_sources s on s.id=(e->>'sourceId')::uuid
    where s.file_ref_version=1
      and atum_private.company_channel_audience(p_actor,p_company,s.channel)
      and (s.state='withdrawn' or exists(select 1
        from atum_private.company_project_source_publications publication
        where publication.company=s.company and publication.project=s.project
          and publication.source=s.id and publication.source_epoch=s.source_epoch
          and publication.publication_generation=s.publication_generation
          and publication.state='active'));
  v_state:=v_doc#>>'{coverage,state}';
  return jsonb_set(v_doc,'{sources}',v_sources);
end $$;
create or replace function atum.company_project_reader_status_read(
  p_actor uuid,p_company uuid,p_project uuid
) returns jsonb language sql security definer set search_path=pg_catalog,pg_temp as $$
  select atum_private.company_project_reader_status_document(p_actor,p_company,p_project)
$$;

alter function atum_private.company_project_brief_document(uuid,uuid,uuid)
  rename to company_project_brief_document_pre_0320;
create function atum_private.company_project_brief_document(
  p_actor uuid,p_company uuid,p_project uuid
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_status jsonb;v_doc jsonb;v_project atum_private.company_projects;
  v_authority jsonb;v_owner_count integer;v_state text;
begin
  v_authority:=atum_private.company_project_source_authority(p_actor,p_company,p_project,false);
  v_status:=atum_private.company_project_reader_status_document(p_actor,p_company,p_project);
  v_state:=v_status#>>'{coverage,state}';
  if v_state='live' then return atum_private.company_project_brief_document_pre_0320(p_actor,p_company,p_project); end if;
  select * into v_project from atum_private.company_projects where company=p_company and id=p_project;
  select count(*) into v_owner_count from atum_private.company_project_members pm
    join atum_private.company_memberships cm on cm.company=pm.company and cm.member=pm.member and cm.state='active'
    join atum.principals h on h.id=pm.member and h.kind='human' and h.state='active'
    where pm.company=p_company and pm.project=p_project;
  return jsonb_build_object('schemaVersion',3,'companyId',p_company,'projectId',p_project,
    'authorityGeneration',(v_authority->>'authorityGeneration')::bigint,
    'sourceGeneration',(v_status->>'sourceGeneration')::bigint,
    'coverage',case when v_state in ('empty','paused','attention') then v_state else 'stale' end,
    'goal',jsonb_build_object('displayName',v_project.display_name),
    'owners',jsonb_build_object('activeCount',v_owner_count),'gaps',case
      when v_status#>'{coverage,gapCode}' is null then '[]'::jsonb
      else jsonb_build_array(jsonb_build_object('code',v_status#>>'{coverage,gapCode}')) end);
end $$;
create or replace function atum.company_project_brief_read(
  p_actor uuid,p_company uuid,p_project uuid
) returns jsonb language sql security definer set search_path=pg_catalog,pg_temp as $$
  select atum_private.company_project_brief_document(p_actor,p_company,p_project)
$$;

alter function atum.company_project_brief_correct(uuid,uuid,uuid,jsonb)
  rename to company_project_brief_correct_pre_0320;
create function atum.company_project_brief_correct(
  p_actor uuid,p_company uuid,p_project uuid,p_input jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_doc jsonb;
begin
  v_doc:=atum_private.company_project_brief_document(p_actor,p_company,p_project);
  if v_doc->>'coverage'<>'live' then raise exception 'matrix_conflict' using errcode='PT409'; end if;
  perform atum.company_project_brief_correct_pre_0320(p_actor,p_company,p_project,p_input);
  return atum_private.company_project_brief_document(p_actor,p_company,p_project);
end $$;

create function atum.company_project_reader_work_v4(
  p_controller uuid,p_credential_digest text,p_after_company uuid default null,
  p_after_project uuid default null
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_items jsonb; v_count integer; v_next jsonb;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    or (p_after_company is null)<>(p_after_project is null) then raise exception 'matrix_denied'; end if;
  if to_regclass('atum_private.company_boards') is null
    or to_regclass('atum_private.company_project_summary_sets_v4') is null then
    raise exception 'matrix_unavailable' using errcode='PT503'; end if;
  perform atum_private.company_project_sources_seed(r.company,r.project)
    from atum_private.company_project_readers r
    where r.controller=p_controller and r.assignment_state in ('active','draining');
  execute $q$
    with candidates as (
      select r.company,r.project,jsonb_build_object(
        'companyId',r.company,'projectId',r.project,
        'authorityGeneration',w.generation,'sourceGeneration',ss.generation,
        'publicationGeneration',greatest(1,max(s.publication_generation)),
        'boardRevision',b.revision,'projectionRevision',ps.projection_revision,
        'assignmentEpoch',r.assignment_epoch,'executorId',r.executor,
        'sources',jsonb_agg(atum_private.company_project_source_ref_v4(s)
          order by s.kind,s.id)
      ) value
      from atum_private.company_project_readers r
      join atum_private.company_workspaces w on w.principal=r.company
      join atum_private.company_project_source_sets ss on ss.company=r.company and ss.project=r.project
      join atum_private.company_project_sources s on s.company=r.company and s.project=r.project
        and atum_private.company_project_source_current(s.id)
      join atum_private.company_boards b on b.company=r.company
      join atum_private.company_project_summary_sets_v4 ps on ps.company=r.company and ps.project=r.project
      where r.controller=$1 and r.assignment_state in ('active','draining')
        and ($2 is null or (r.company,r.project)>($2,$3))
      group by r.company,r.project,w.generation,ss.generation,b.revision,ps.projection_revision,
        r.assignment_epoch,r.executor
      order by r.company,r.project limit 101
    ), numbered as (select c.*,row_number() over(order by company,project) position from candidates c)
    select coalesce(jsonb_agg(value order by company,project) filter(where position<=100),'[]'::jsonb),
      count(*),(jsonb_agg(jsonb_build_object('companyId',company,'projectId',project)
        order by company,project) filter(where position=100))->0
    from numbered
  $q$ into v_items,v_count,v_next using p_controller,p_after_company,p_after_project;
  return jsonb_build_object('schemaVersion',4,'items',v_items,
    'nextCursor',case when v_count>100 then translate(rtrim(encode(
      convert_to(v_next::text,'UTF8'),'base64'),'='),'+/','-_') else null end);
end $$;

create function atum.company_project_reader_receipt_commit_v4(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_project_readers; s atum_private.company_project_sources;
  ss atum_private.company_project_source_sets; w atum_private.company_workspaces;
  rm atum_private.company_project_reader_memberships; ch atum_private.company_channels;
  f1 atum_private.company_drive_files; f2 atum_private.company_drive_files_v12;
  v_holder uuid; v_epoch bigint; v_observed timestamptz; v_valid timestamptz;
  v_file jsonb; v_room text; v_keys text[];
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or octet_length(p_input::text)>24576
    or p_input->>'schemaVersion'<>'4' or p_input->>'operation'<>'commit_receipt'
    or p_input->>'companyId'!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or p_input->>'projectId'!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or p_input->>'sourceId'!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or p_input->>'holderId'!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or length(coalesce(p_input->>'leaseToken','')) not between 32 and 512
    or p_input->>'leaseToken'!~'^[A-Za-z0-9_-]+$'
    or p_input->>'kind' not in ('channel','company_file')
    or jsonb_typeof(p_input->'authorityGeneration')<>'number'
    or jsonb_typeof(p_input->'sourceGeneration')<>'number'
    or jsonb_typeof(p_input->'publicationGeneration')<>'number'
    or jsonb_typeof(p_input->'sourceEpoch')<>'number'
    or jsonb_typeof(p_input->'assignmentEpoch')<>'number'
  then raise exception 'matrix_invalid'; end if;
  select array_agg(k order by k) into v_keys from jsonb_object_keys(p_input) k;
  if p_input->>'kind'='channel' then
    if v_keys is distinct from array['assignmentEpoch','authorityGeneration','checkpointValidUntil',
      'companyId','factsStreamPosition','holderId','kind','leaseToken','observedAt',
      'observedStreamPosition','operation','policyWitness','projectId','publicationGeneration',
      'roomId','schemaVersion','sourceEpoch','sourceGeneration','sourceId','throughEventId'] then
      raise exception 'matrix_invalid'; end if;
  elsif v_keys is distinct from array['assignmentEpoch','authorityGeneration','checkpointValidUntil',
      'companyId','factsStreamPosition','file','holderId','kind','leaseToken','observedAt',
      'observedStreamPosition','operation','projectId','publicationGeneration','schemaVersion',
      'sourceEpoch','sourceGeneration','sourceId'] then raise exception 'matrix_invalid'; end if;
  begin
    v_observed:=(p_input->>'observedAt')::timestamptz;
    v_valid:=(p_input->>'checkpointValidUntil')::timestamptz;
  exception when others then raise exception 'matrix_invalid'; end;
  if v_observed<clock_timestamp()-interval '5 minutes' or v_observed>clock_timestamp()+interval '1 minute'
    or v_valid<=clock_timestamp() or v_valid>v_observed+interval '5 minutes' then
    raise exception 'matrix_denied'; end if;
  v_holder:=(p_input->>'holderId')::uuid;v_epoch:=(p_input->>'assignmentEpoch')::bigint;
  r:=atum_private.company_project_reader_assert_term(p_controller,p_credential_digest,p_executor,
    v_holder,p_input->>'leaseToken',v_epoch);
  if (r.company,r.project) is distinct from ((p_input->>'companyId')::uuid,(p_input->>'projectId')::uuid)
    or r.trust<>'active' or r.session_state<>'active' then raise exception 'matrix_denied'; end if;
  perform atum_private.company_project_source_publication_refresh(r.company,r.project);
  select * into w from atum_private.company_workspaces where principal=r.company for share;
  select * into ss from atum_private.company_project_source_sets
    where company=r.company and project=r.project for share;
  select * into s from atum_private.company_project_sources
    where company=r.company and project=r.project and id=(p_input->>'sourceId')::uuid for share;
  if not found or not atum_private.company_project_source_current(s.id)
    or s.kind<>p_input->>'kind' or w.generation<>(p_input->>'authorityGeneration')::bigint
    or ss.generation<>(p_input->>'sourceGeneration')::bigint
    or s.source_epoch<>(p_input->>'sourceEpoch')::bigint
    or s.publication_generation<>(p_input->>'publicationGeneration')::bigint then
    raise exception 'matrix_denied'; end if;
  if s.kind='channel' then
    if jsonb_typeof(p_input->'observedStreamPosition')<>'number'
      or jsonb_typeof(p_input->'factsStreamPosition')<>'number'
      or (p_input->>'factsStreamPosition')::bigint<(p_input->>'observedStreamPosition')::bigint
      or p_input->>'roomId' is distinct from atum_private.company_project_reader_ready_room(s.company,s.channel)
      or p_input->>'throughEventId'!~'^\$[!-~]+$' or p_input->>'policyWitness'!~'^[a-f0-9]{64}$'
      then raise exception 'matrix_denied'; end if;
    select * into ch from atum_private.company_channels where company=s.company and id=s.channel for share;
    select * into rm from atum_private.company_project_reader_memberships
      where reader=r.executor and source=s.id for share;
    if not found or rm.reconciled_desired is distinct from true
      or rm.reconciled_authority_generation<>w.generation
      or rm.reconciled_channel_generation<>ch.generation
      or rm.reconciled_source_generation<>ss.generation
      or rm.reconciled_assignment_epoch<>r.assignment_epoch
      or rm.reconciled_room is distinct from p_input->>'roomId'
      or rm.policy_witness is distinct from p_input->>'policyWitness' then raise exception 'matrix_denied'; end if;
  else
    if p_input->'observedStreamPosition'<>'null'::jsonb
      or p_input->'factsStreamPosition'<>'null'::jsonb then raise exception 'matrix_invalid'; end if;
    v_file:=atum_private.company_project_source_ref_v4(s)->'file';
    if p_input->'file' is distinct from v_file then raise exception 'matrix_denied'; end if;
    if s.file_ref_version=1 then select * into f1 from atum_private.company_drive_files where id=s.file;
    else select * into f2 from atum_private.company_drive_files_v12 where id=s.file_v12; end if;
  end if;
  insert into atum_private.company_project_reader_receipts(
    company,project,source,reader,kind,state,gap_code,authority_generation,source_generation,
    assignment_epoch,room,through_event,file,file_v12,file_ref_version,file_revision,file_sha256,file_size,policy_witness,
    observed_at,input,schema_version,source_epoch,publication_generation,checkpoint_valid_until,
    observed_stream_position,facts_stream_position
  ) values(r.company,r.project,s.id,r.executor,s.kind,'live',null,w.generation,ss.generation,
    r.assignment_epoch,case when s.kind='channel' then p_input->>'roomId' end,
    case when s.kind='channel' then p_input->>'throughEventId' end,
    case when s.kind='company_file' and s.file_ref_version=1 then s.file end,
    case when s.kind='company_file' and s.file_ref_version=2 then s.file_v12 end,
    s.file_ref_version,1,
    case when s.kind='company_file' then v_file->>'sha256' end,
    case when s.kind='company_file' then (v_file->>'size')::integer end,
    case when s.kind='channel' then p_input->>'policyWitness' end,v_observed,p_input,4,
    s.source_epoch,s.publication_generation,v_valid,
    case when s.kind='channel' then (p_input->>'observedStreamPosition')::bigint end,
    case when s.kind='channel' then (p_input->>'factsStreamPosition')::bigint end)
  on conflict(company,project,source) do update set
    reader=excluded.reader,kind=excluded.kind,state='live',gap_code=null,
    authority_generation=excluded.authority_generation,source_generation=excluded.source_generation,
    assignment_epoch=excluded.assignment_epoch,room=excluded.room,through_event=excluded.through_event,
    file=excluded.file,file_v12=excluded.file_v12,file_ref_version=excluded.file_ref_version,
    file_revision=excluded.file_revision,file_sha256=excluded.file_sha256,
    file_size=excluded.file_size,policy_witness=excluded.policy_witness,observed_at=excluded.observed_at,
    input=excluded.input,schema_version=4,source_epoch=excluded.source_epoch,
    publication_generation=excluded.publication_generation,
    checkpoint_valid_until=excluded.checkpoint_valid_until,
    observed_stream_position=excluded.observed_stream_position,
    facts_stream_position=excluded.facts_stream_position,updated_at=clock_timestamp();
  return jsonb_build_object('schemaVersion',4,'recorded',true,'sourceId',s.id,
    'sourceEpoch',s.source_epoch,'publicationGeneration',s.publication_generation,'observedAt',v_observed);
end $$;

-- Exact target-scoped v2 reader grant. Human v1 and v2 download paths remain
-- unchanged; only a grant present in this table enters the reader branch.
create function atum.company_project_reader_file_grant_v4(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_project_readers;s atum_private.company_project_sources;
  f atum_private.company_drive_files_v12;g atum_private.company_drive_file_download_grants_v12;
  w atum_private.company_workspaces;ss atum_private.company_project_source_sets;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k) is distinct from
      array['assignmentEpoch','authorityGeneration','companyId','file','holderId','leaseToken',
        'projectId','publicationGeneration','schemaVersion','sourceEpoch','sourceGeneration','sourceId']
    or p_input->>'schemaVersion'<>'4' then raise exception 'matrix_invalid'; end if;
  r:=atum_private.company_project_reader_assert_term(p_controller,p_credential_digest,p_executor,
    (p_input->>'holderId')::uuid,p_input->>'leaseToken',(p_input->>'assignmentEpoch')::bigint);
  perform atum_private.company_project_source_publication_refresh(r.company,r.project);
  select * into s from atum_private.company_project_sources where company=r.company and project=r.project
    and id=(p_input->>'sourceId')::uuid and kind='company_file' and file_ref_version=2 for share;
  select * into w from atum_private.company_workspaces where principal=r.company for share;
  select * into ss from atum_private.company_project_source_sets where company=r.company and project=r.project for share;
  select * into f from atum_private.company_drive_files_v12 where id=s.file_v12 and state='ready' for share;
  if s.id is null or f.id is null or not atum_private.company_project_source_current(s.id)
    or p_input->'file' is distinct from atum_private.company_drive_file_ref_v12(f)
    or p_input->>'companyId'<>r.company::text or p_input->>'projectId'<>r.project::text
    or (p_input->>'authorityGeneration')::bigint<>w.generation
    or (p_input->>'sourceGeneration')::bigint<>ss.generation
    or (p_input->>'sourceEpoch')::bigint<>s.source_epoch
    or (p_input->>'publicationGeneration')::bigint<>s.publication_generation then raise exception 'matrix_denied'; end if;
  insert into atum_private.company_drive_file_download_grants_v12(file,actor,viewer_epoch,audience_generation)
    values(f.id,r.principal,r.assignment_epoch,s.publication_generation) returning * into g;
  insert into atum_private.company_project_reader_file_grants_v12(
    grant_id,reader,company,project,source,file,source_epoch,publication_generation,
    authority_generation,source_generation,assignment_epoch,lease_generation,expires_at
  ) values(g.id,r.executor,r.company,r.project,s.id,f.id,s.source_epoch,s.publication_generation,
    w.generation,ss.generation,r.assignment_epoch,r.lease_generation,g.expires_at);
  return jsonb_build_object('schemaVersion',4,'sourceId',s.id,'file',atum_private.company_drive_file_ref_v12(f),
    'downloadGrantId',g.id,'expiresAt',floor(extract(epoch from g.expires_at))::bigint);
end $$;

alter function atum.company_drive_file_download_check_v12(uuid,uuid)
  rename to company_drive_file_download_check_v12_pre_0320;
create function atum.company_drive_file_download_check_v12(p_grant uuid,p_file uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare rg atum_private.company_project_reader_file_grants_v12;
  r atum_private.company_project_readers;s atum_private.company_project_sources;
  f atum_private.company_drive_files_v12;sp atum_private.company_drive_spaces;
begin
  select * into rg from atum_private.company_project_reader_file_grants_v12
    where grant_id=p_grant and file=p_file and expires_at>clock_timestamp() for update;
  if not found then return atum.company_drive_file_download_check_v12_pre_0320(p_grant,p_file); end if;
  select * into r from atum_private.company_project_readers where executor=rg.reader for share;
  select * into s from atum_private.company_project_sources where id=rg.source for share;
  select * into f from atum_private.company_drive_files_v12 where id=rg.file and state='ready' for share;
  if r.assignment_state<>'active' or r.trust<>'active' or r.session_state<>'active'
    or r.session_expires<=clock_timestamp() or r.lease_expires<=clock_timestamp()
    or r.assignment_epoch<>rg.assignment_epoch or r.lease_generation<>rg.lease_generation
    or not atum_private.company_project_source_current(s.id)
    or s.source_epoch<>rg.source_epoch or s.publication_generation<>rg.publication_generation
    or (select generation from atum_private.company_workspaces where principal=rg.company)<>rg.authority_generation
    or (select generation from atum_private.company_project_source_sets
      where company=rg.company and project=rg.project)<>rg.source_generation
    then raise exception 'audience_revoked' using errcode='42501'; end if;
  select * into sp from atum_private.company_drive_spaces where company=f.company and state='active'
    and desired_generation=reconciled_generation for share;
  if not found then raise exception 'matrix_unavailable' using errcode='PT503'; end if;
  return jsonb_build_object('schemaVersion',2,'fileId',f.id,'spaceId',sp.space_id,
    'rootResource',sp.root_resource,'resource',f.resource,'etag',f.etag,'name',f.name,
    'contentType',f.content_type,'size',f.byte_size,'sha256',f.sha256);
end $$;

revoke all on function atum_private.company_project_channel_publishable(uuid,uuid,uuid),
  atum_private.company_project_publication_digest(uuid,uuid,uuid),
  atum_private.company_project_source_ref_v4(atum_private.company_project_sources),
  atum_private.company_project_sources_seed(uuid,uuid),
  atum_private.company_project_source_current(uuid),
  atum_private.company_project_source_publication_refresh(uuid,uuid),
  atum_private.company_project_source_publication_sync(),
  atum_private.company_project_source_guard_v4(),
  atum_private.company_project_sources_document_pre_0320(uuid,uuid,uuid),
  atum_private.company_project_sources_document(uuid,uuid,uuid),
  atum.company_project_sources_command_pre_0320(uuid,uuid,uuid,jsonb),
  atum.company_project_sources_command(uuid,uuid,uuid,jsonb),
  atum_private.company_project_reader_status_document_pre_0320(uuid,uuid,uuid),
  atum_private.company_project_reader_status_document(uuid,uuid,uuid),
  atum_private.company_project_brief_document_pre_0320(uuid,uuid,uuid),
  atum_private.company_project_brief_document(uuid,uuid,uuid),
  atum.company_project_brief_correct_pre_0320(uuid,uuid,uuid,jsonb),
  atum.company_project_brief_correct(uuid,uuid,uuid,jsonb),
  atum.company_project_reader_work_v4(uuid,text,uuid,uuid),
  atum.company_project_reader_receipt_commit_v4(uuid,text,uuid,jsonb),
  atum.company_project_reader_file_grant_v4(uuid,text,uuid,jsonb),
  atum.company_drive_file_download_check_v12(uuid,uuid),
  atum.company_drive_file_download_check_v12_pre_0320(uuid,uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.company_project_reader_work_v4(uuid,text,uuid,uuid),
  atum.company_project_reader_receipt_commit_v4(uuid,text,uuid,jsonb),
  atum.company_project_reader_file_grant_v4(uuid,text,uuid,jsonb),
  atum.company_project_sources_command(uuid,uuid,uuid,jsonb),
  atum.company_project_brief_correct(uuid,uuid,uuid,jsonb)
  to service_role;
grant execute on function atum.company_drive_file_download_check_v12(uuid,uuid)
  to atum_drive_ingress;

commit;
