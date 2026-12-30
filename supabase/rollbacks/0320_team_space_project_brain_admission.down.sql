begin;
set local lock_timeout='10s';

do $guard$ begin
  if exists(select 1 from atum_private.company_project_sources where file_ref_version<>1)
    or exists(select 1 from atum_private.company_project_reader_receipts where schema_version<>2)
    or exists(select 1 from atum_private.company_project_reader_file_grants_v12)
  then raise exception '0320 rollback refused: v4 source, receipt or grant state exists'; end if;
end $guard$;

drop function if exists atum.company_project_reader_file_grant_v4(uuid,text,uuid,jsonb);
drop function if exists atum.company_project_reader_receipt_commit_v4(uuid,text,uuid,jsonb);
drop function if exists atum.company_project_reader_work_v4(uuid,text,uuid,uuid);

drop function atum.company_drive_file_download_check_v12(uuid,uuid);
alter function atum.company_drive_file_download_check_v12_pre_0320(uuid,uuid)
  rename to company_drive_file_download_check_v12;
revoke all on function atum.company_drive_file_download_check_v12(uuid,uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.company_drive_file_download_check_v12(uuid,uuid) to atum_drive_ingress;

drop function atum.company_project_brief_correct(uuid,uuid,uuid,jsonb);
alter function atum.company_project_brief_correct_pre_0320(uuid,uuid,uuid,jsonb)
  rename to company_project_brief_correct;
revoke all on function atum.company_project_brief_correct(uuid,uuid,uuid,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.company_project_brief_correct(uuid,uuid,uuid,jsonb) to service_role;

drop function atum.company_project_brief_read(uuid,uuid,uuid);
drop function atum_private.company_project_brief_document(uuid,uuid,uuid);
alter function atum_private.company_project_brief_document_pre_0320(uuid,uuid,uuid)
  rename to company_project_brief_document;
create function atum.company_project_brief_read(p_actor uuid,p_company uuid,p_project uuid)
returns jsonb language sql security definer set search_path=pg_catalog,pg_temp as $$
  select atum_private.company_project_brief_document(p_actor,p_company,p_project)
$$;
revoke all on function atum_private.company_project_brief_document(uuid,uuid,uuid),
  atum.company_project_brief_read(uuid,uuid,uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.company_project_brief_read(uuid,uuid,uuid) to service_role;

drop function atum.company_project_reader_status_read(uuid,uuid,uuid);
drop function atum_private.company_project_reader_status_document(uuid,uuid,uuid);
alter function atum_private.company_project_reader_status_document_pre_0320(uuid,uuid,uuid)
  rename to company_project_reader_status_document;
create function atum.company_project_reader_status_read(p_actor uuid,p_company uuid,p_project uuid)
returns jsonb language sql security definer set search_path=pg_catalog,pg_temp as $$
  select atum_private.company_project_reader_status_document(p_actor,p_company,p_project)
$$;
revoke all on function atum_private.company_project_reader_status_document(uuid,uuid,uuid),
  atum.company_project_reader_status_read(uuid,uuid,uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.company_project_reader_status_read(uuid,uuid,uuid) to service_role;

drop function atum.company_project_sources_command(uuid,uuid,uuid,jsonb);
alter function atum.company_project_sources_command_pre_0320(uuid,uuid,uuid,jsonb)
  rename to company_project_sources_command;
drop function atum.company_project_sources_read(uuid,uuid,uuid);
drop function atum_private.company_project_sources_document(uuid,uuid,uuid);
alter function atum_private.company_project_sources_document_pre_0320(uuid,uuid,uuid)
  rename to company_project_sources_document;
create function atum.company_project_sources_read(p_actor uuid,p_company uuid,p_project uuid)
returns jsonb language sql security definer set search_path=pg_catalog,pg_temp as $$
  select atum_private.company_project_sources_document(p_actor,p_company,p_project)
$$;
revoke all on function atum_private.company_project_sources_document(uuid,uuid,uuid),
  atum.company_project_sources_read(uuid,uuid,uuid),
  atum.company_project_sources_command(uuid,uuid,uuid,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.company_project_sources_read(uuid,uuid,uuid),
  atum.company_project_sources_command(uuid,uuid,uuid,jsonb) to service_role;

drop trigger if exists company_project_source_seed_file_v2 on atum_private.company_drive_files_v12;
drop trigger if exists company_project_source_seed_file_v1 on atum_private.company_drive_files;
drop trigger if exists company_project_source_seed_channel on atum_private.company_channels;
drop trigger if exists company_project_source_publication_sync on atum_private.company_project_sources;
drop trigger if exists company_project_source_guard_v4 on atum_private.company_project_sources;
drop function if exists atum_private.company_project_source_seed_change();
drop function if exists atum_private.company_project_source_guard_v4();
drop function if exists atum_private.company_project_source_publication_sync();
drop function if exists atum_private.company_project_sources_seed(uuid,uuid);
drop function if exists atum_private.company_project_source_publication_refresh(uuid,uuid);
drop function if exists atum_private.company_project_source_current(uuid);
drop function if exists atum_private.company_project_source_ref_v4(atum_private.company_project_sources);
drop function if exists atum_private.company_project_publication_digest(uuid,uuid,uuid);
drop function if exists atum_private.company_project_channel_publishable(uuid,uuid,uuid);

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
    and to_jsonb(cr.reconciled_members)=coalesce((select jsonb_agg(cm.member order by cm.member)
      from atum_private.company_memberships cm join atum.principals h on h.id=cm.member
      where cm.company=p_company and cm.state='active' and h.kind='human' and h.state='active'),'[]'::jsonb)
    and to_jsonb(cr.reconciled_exclusions)=coalesce((select jsonb_agg(x.member order by x.member)
      from atum_private.company_member_removal_channels x join atum_private.company_memberships cm
        on cm.company=x.company and cm.member=x.member
      where x.company=p_company and x.channel=p_channel and cm.state in ('revoking','removed')),'[]'::jsonb)
$$;

create or replace function atum_private.company_project_reader_receipt_current(
  p_reader uuid,p_source uuid,p_authority_generation bigint,p_source_generation bigint,p_assignment_epoch bigint
) returns boolean language sql security definer set search_path=pg_catalog,pg_temp stable as $$
  select exists(select 1 from atum_private.company_project_reader_receipts x
    join atum_private.company_project_sources s on s.company=x.company and s.project=x.project and s.id=x.source
    join atum_private.company_project_readers r on r.executor=x.reader
    left join atum_private.company_drive_files f on f.id=s.file
    left join atum_private.company_channels ch on ch.company=s.company and ch.id=s.channel
    left join atum_private.company_project_reader_memberships rm on rm.reader=r.executor and rm.source=s.id
    where x.reader=p_reader and x.source=p_source and s.state='active'
      and r.assignment_state in ('active','draining')
      and x.authority_generation=p_authority_generation and x.source_generation=p_source_generation
      and x.assignment_epoch=p_assignment_epoch and (x.state<>'live' or (
        r.trust='active' and r.session_state='active' and r.session_expires>clock_timestamp()
        and r.lease_expires>clock_timestamp()
        and exists(select 1 from atum_private.company_project_reader_custody custody
          where custody.reader=r.executor and custody.assignment_epoch=r.assignment_epoch)
        and ((s.kind='company_file' and f.state='published' and f.revision=1
            and x.file=f.id and x.file_revision=f.revision and x.file_sha256=f.sha256 and x.file_size=f.byte_size)
          or (s.kind='channel' and x.room=atum_private.company_project_reader_ready_room(s.company,s.channel)
            and rm.reconciled_desired=true and rm.reconciled_authority_generation=p_authority_generation
            and rm.reconciled_channel_generation=ch.generation and rm.reconciled_source_generation=p_source_generation
            and rm.reconciled_assignment_epoch=p_assignment_epoch and rm.reconciled_room=x.room
            and rm.policy_witness=x.policy_witness))))
  )
$$;

drop table atum_private.company_project_reader_file_grants_v12;
drop table atum_private.company_project_source_publications;
alter table atum_private.company_project_reader_receipts
  drop constraint company_project_reader_receipt_ref_v4_check,
  drop constraint company_project_reader_receipt_v4_position_check,
  drop constraint company_project_reader_receipt_v4_checkpoint_check,
  drop column facts_stream_position,drop column observed_stream_position,
  drop column checkpoint_valid_until,drop column file_v12,drop column file_ref_version,
  drop column publication_generation,drop column source_epoch,drop column schema_version;
alter table atum_private.company_project_reader_receipts
  add constraint company_project_reader_receipts_ref_check check(
    (kind='channel' and (state<>'live' or room is not null and through_event is not null and policy_witness is not null)
      and file is null and file_revision is null and file_sha256 is null and file_size is null)
    or (kind='company_file' and room is null and through_event is null and policy_witness is null
      and (state<>'live' or file is not null and file_revision=1 and file_sha256 is not null and file_size is not null)));
alter table atum_private.company_project_sources
  drop constraint company_project_sources_ref_v4_check,
  drop column file_v12,drop column file_ref_version,drop column publication_generation,drop column source_epoch;
alter table atum_private.company_project_sources
  add constraint company_project_sources_ref_check check(
    (kind='channel' and file is null and file_revision is null)
    or (kind='company_file' and file is not null and file_revision=1));

commit;
