-- Roll back T3b2 only before any reader identity or operated receipt exists.
begin;

do $$
begin
  if exists(select 1 from atum_private.company_project_readers)
    or exists(select 1 from atum_private.company_project_reader_custody)
    or exists(select 1 from atum_private.company_project_reader_receipts)
    or exists(select 1 from atum_private.company_project_reader_file_grants)
    or exists(select 1 from atum_private.company_project_reader_memberships
      where reconciled_desired is not null) then
    raise exception 'unsafe_0231_rollback';
  end if;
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
  authority:=atum_private.company_drive_authority(g.actor,f.company,f.channel,p_operation='upload');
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

drop trigger if exists company_project_reader_membership_sync
  on atum_private.company_project_sources;
drop trigger if exists company_project_reader_identity_guard
  on atum_private.company_project_readers;
drop trigger if exists company_project_reader_manager_guard
  on atum_private.company_channel_manager;
drop trigger if exists company_project_reader_agent_guard on atum.matrix_agents;
drop trigger if exists company_project_reader_human_guard
  on atum_private.human_matrix_users;

drop function if exists atum.company_project_reader_receipt_commit(uuid,text,uuid,jsonb);
drop function if exists atum.company_project_reader_file_grant(uuid,text,uuid,jsonb,text);
drop function if exists atum.company_project_reader_membership_reconciled(uuid,text,jsonb);
drop function if exists atum.company_project_reader_channel_members(uuid,text,uuid,uuid);
drop function if exists atum.company_project_reader_membership_work(uuid,text,uuid,uuid);
drop function if exists atum.company_project_reader_status_read(uuid,uuid,uuid);
drop function if exists atum.company_project_reader_work(uuid,text,uuid,uuid);
drop function if exists atum.company_project_reader_controller(uuid,text,uuid,jsonb);
drop function if exists atum.company_project_reader_assign(uuid,text,uuid,uuid,text,text,text);
drop function if exists atum_private.company_project_reader_membership_plan(uuid,text,uuid,uuid);
drop function if exists atum_private.company_project_reader_status_document(uuid,uuid,uuid);
drop function if exists atum_private.company_project_reader_assert_term(uuid,text,uuid,uuid,text,bigint);
drop function if exists atum_private.company_project_reader_drive_authority(uuid,uuid,text);
drop function if exists atum_private.company_project_reader_work_item(atum_private.company_project_readers);
drop function if exists atum_private.company_project_reader_projection(atum_private.company_project_readers);
drop function if exists atum_private.company_project_reader_receipt_current(uuid,uuid,bigint,bigint,bigint);
drop function if exists atum_private.company_project_reader_ready_room(uuid,uuid);
drop function if exists atum_private.company_project_reader_membership_sync();
drop function if exists atum_private.company_project_reader_identity_guard();
drop function if exists atum_private.company_project_reader_manager_guard();
drop function if exists atum_private.company_project_reader_agent_guard();
drop function if exists atum_private.company_project_reader_human_guard();

drop table if exists atum_private.company_project_reader_receipts;
drop table if exists atum_private.company_project_reader_file_grants;
drop table if exists atum_private.company_project_reader_memberships;
drop table if exists atum_private.company_project_reader_custody;
drop table if exists atum_private.company_project_readers;

commit;
