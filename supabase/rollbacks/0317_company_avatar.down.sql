begin;
set local lock_timeout='10s';

do $guard$
begin
  if to_regprocedure('atum.company_set_avatar(uuid,uuid,jsonb)') is null
    or to_regprocedure('atum.company_room_target_plan_v13(uuid,text,uuid,jsonb,bigint)') is null
    or to_regprocedure('atum.company_room_target_reconciled_v13(uuid,text,uuid,jsonb,jsonb)') is null
    or to_regprocedure('atum.company_channel_work_v11_pre_0317(uuid,text,bigint,uuid,uuid)') is null
    or to_regprocedure('atum_private.company_channel_room_projection_pre_0317(uuid,uuid)') is null then
    raise exception '0317 rollback refused: migration is absent or predecessor bodies are unavailable';
  end if;
end $guard$;

drop function atum.company_room_target_reconciled_v13(uuid,text,uuid,jsonb,jsonb);
drop function atum.company_room_target_plan_v13(uuid,text,uuid,jsonb,bigint);
drop function atum.company_set_avatar(uuid,uuid,jsonb);
drop function atum.company_channel_work_v11(uuid,text,bigint,uuid,uuid);
drop function atum_private.company_channel_room_projection(uuid,uuid);
alter function atum.company_channel_work_v11_pre_0317(uuid,text,bigint,uuid,uuid)
  rename to company_channel_work_v11;
alter function atum_private.company_channel_room_projection_pre_0317(uuid,uuid)
  rename to company_channel_room_projection;

delete from atum_private.company_admin_audit where event='avatar';
delete from atum_private.company_admin_requests where operation='set_avatar';
alter table atum_private.company_admin_audit drop constraint company_admin_audit_event_check;
alter table atum_private.company_admin_audit add constraint company_admin_audit_event_check
  check(event in ('membership','role','ownership','policy','invitation'));
alter table atum_private.company_channel_rooms drop column reconciled_avatar_revision;
alter table atum_private.company_workspaces drop constraint company_workspace_avatar_revision_complete,
  drop column avatar_revision,drop column avatar_uri;

revoke all on function atum.company_channel_work_v11(uuid,text,bigint,uuid,uuid)
  from public,anon,authenticated,service_role;
revoke all on function atum_private.company_channel_room_projection(uuid,uuid)
  from public,anon,authenticated,service_role;
grant execute on function atum.company_channel_work_v11(uuid,text,bigint,uuid,uuid) to service_role;

commit;
