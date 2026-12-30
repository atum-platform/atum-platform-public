-- 0279 rollback: remove the dormant conversation/file v1.2 authority and
-- restore 0278's removal-completion wrapper. Refuse rather than discard any
-- conversation or file data. Forward migration: 0279_team_space_conversations_files.sql.
begin;
set local lock_timeout='10s';

do $guard$ begin
  if to_regprocedure('atum.company_member_removal_complete_pre_0279(uuid,text,uuid,uuid)') is null
    or to_regclass('atum_private.company_conversations') is null
    or to_regclass('atum_private.company_drive_files_v12') is null then
    raise exception '0279 rollback refused: predecessor or forward state missing';
  end if;
  if exists(select 1 from atum_private.company_conversations)
    or exists(select 1 from atum_private.company_drive_files_v12) then
    raise exception '0279 rollback refused: conversation or file authority has live data';
  end if;
end $guard$;

drop trigger company_conversation_membership_changed on atum_private.company_memberships;
drop function atum.company_room_target_reconciled_v12(uuid,text,uuid,jsonb,jsonb);
drop function atum.company_room_target_plan_v12(uuid,text,uuid,jsonb,bigint);
drop function atum.company_drive_file_download_check_v12(uuid,uuid);
drop function atum.company_drive_file_ingress_settle_v12(uuid,uuid,text,jsonb,text,integer,text,text);
drop function atum.company_drive_file_ingress_check_v12(uuid,uuid);
drop function atum.company_drive_file_preview_settle_v12(uuid,text,text,integer);
drop function atum.company_drive_file_preview_v12(uuid,jsonb);
drop function atum.company_drive_file_download_grant_v12(uuid,jsonb);
drop function atum.company_drive_file_status_v12(uuid,jsonb);
drop function atum.company_drive_file_publish_v12(uuid,jsonb);
drop function atum.company_drive_file_reserve_v12(uuid,jsonb);
drop function atum.company_file_audience_v12(uuid,uuid,text,uuid,bigint,bigint);
drop function atum.company_conversation_command_v15(uuid,text,uuid,uuid,jsonb);
drop function atum.company_conversation_read_v15(uuid,text,uuid,uuid);
drop function atum.company_member_removal_complete(uuid,text,uuid,uuid);
alter function atum.company_member_removal_complete_pre_0279(uuid,text,uuid,uuid)
  rename to company_member_removal_complete;

drop function atum_private.company_drive_file_request_v12(uuid,uuid,text,uuid,jsonb,jsonb);
drop function atum_private.company_drive_file_assert_v12(uuid,jsonb,bigint,bigint,boolean);
drop function atum_private.company_drive_file_ref_v12(atum_private.company_drive_files_v12);
drop function atum_private.company_file_target_assert_v12(uuid,uuid,jsonb,bigint,bigint,boolean);
drop function atum_private.company_file_reader_fence_v12(uuid,uuid,text,uuid);
drop function atum_private.company_conversation_projection(uuid,uuid,uuid);
drop function atum_private.company_conversation_membership_changed();
drop function atum_private.company_conversation_audience(uuid,uuid,uuid);
drop function atum_private.company_conversation_digest(uuid,text,uuid[]);

drop table atum_private.company_drive_file_previews_v12;
drop table atum_private.company_drive_file_download_grants_v12;
drop table atum_private.company_drive_file_v12_requests;
drop table atum_private.company_drive_files_v12;
drop table atum_private.company_conversation_rooms;
drop table atum_private.company_conversation_requests;
drop table atum_private.company_conversation_hidden;
drop table atum_private.company_conversation_participants;
drop table atum_private.company_conversations;

revoke all on function atum.company_member_removal_complete(uuid,text,uuid,uuid)
  from public,anon,authenticated,service_role;
grant execute on function atum.company_member_removal_complete(uuid,text,uuid,uuid) to service_role;
commit;
