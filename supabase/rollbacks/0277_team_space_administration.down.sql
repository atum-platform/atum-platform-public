-- 0277 rollback: restore 0276 administration/workspace entry points and remove
-- the unused 1.2/1.3 authority. Refuse if the new journals contain live writes.
begin;
set local lock_timeout='10s';

do $guard$ begin
  if to_regprocedure('atum.company_member_revoke_pre_0277(text,uuid,uuid,uuid,uuid,jsonb)') is null
    or to_regprocedure('atum.company_account_deletion_pre_0277(uuid,uuid)') is null
    or to_regprocedure('atum.company_workspace_command_v11_pre_0277(uuid,text,uuid,jsonb)') is null
    or to_regprocedure('atum.company_workspace_command_pre_0277(uuid,text,uuid,jsonb)') is null then
    raise exception '0277 rollback refused: predecessor state missing';
  end if;
  if exists(select 1 from atum_private.company_admin_requests)
    or exists(select 1 from atum_private.company_admin_audit)
    or exists(select 1 from atum_private.company_invite_links)
    or exists(select 1 from atum_private.company_invite_link_requests) then
    raise exception '0277 rollback refused: administration authority has live writes';
  end if;
end $guard$;

drop function atum.company_workspace_command(uuid,text,uuid,jsonb);
drop function atum.company_workspace_command_v11(uuid,text,uuid,jsonb);
drop function atum.company_account_deletion(uuid,uuid);
drop function atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb);
alter function atum.company_workspace_command_pre_0277(uuid,text,uuid,jsonb)
  rename to company_workspace_command;
alter function atum.company_workspace_command_v11_pre_0277(uuid,text,uuid,jsonb)
  rename to company_workspace_command_v11;
alter function atum.company_account_deletion_pre_0277(uuid,uuid)
  rename to company_account_deletion;
alter function atum.company_member_revoke_pre_0277(text,uuid,uuid,uuid,uuid,jsonb)
  rename to company_member_revoke;

drop function atum.company_invite_link_command(uuid,text,uuid,uuid,uuid,jsonb,text);
drop function atum.company_admin_command(uuid,text,uuid,uuid,jsonb);
drop function atum_private.company_invite_link_summary(atum_private.company_invite_links,boolean);
drop function atum_private.company_invite_link_state(atum_private.company_invite_links,boolean);
drop function atum_private.company_admin_store(uuid,uuid,text,uuid,uuid,jsonb,jsonb);
drop function atum_private.company_admin_snapshot(uuid,uuid);
drop function atum_private.company_invitation_projection(uuid);
drop function atum_private.company_inviter_projection(uuid,uuid);
drop function atum_private.company_invitation_expire(uuid,uuid);
drop function atum_private.company_role_v13(uuid,uuid);

drop table atum_private.company_invite_link_requests;
drop table atum_private.company_invite_links;
drop table atum_private.company_admin_audit;
drop table atum_private.company_admin_requests;
drop table atum_private.company_invitation_attempts;

drop trigger company_workspace_owner_before_insert on atum_private.company_workspaces;
drop function atum_private.company_workspace_owner_default();
drop trigger company_membership_admission_epoch_default on atum_private.company_memberships;
drop function atum_private.company_membership_admission_epoch_default();
alter table atum_private.company_memberships drop column admission_epoch;
alter table atum_private.company_workspaces drop column channel_creation_policy,drop column owner;

revoke all on function atum.company_workspace_command(uuid,text,uuid,jsonb),
  atum.company_workspace_command_v11(uuid,text,uuid,jsonb),
  atum.company_account_deletion(uuid,uuid),
  atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb)
  from public,anon,authenticated,service_role;
grant execute on function atum.company_workspace_command(uuid,text,uuid,jsonb),
  atum.company_workspace_command_v11(uuid,text,uuid,jsonb),
  atum.company_account_deletion(uuid,uuid),
  atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb) to service_role;
commit;
