-- Destructive rollback is allowed only while no invitation lacks a handle. Once one
-- exists, the predecessor cannot represent it: keep the forward schema and repair forward.
begin;

do $$ begin
  if exists(select 1 from atum_private.company_invitation_attempts where target_handle is null) then
    raise exception '0389 rollback refused: handle-less invitation evidence exists';
  end if;
end $$;

drop function atum.company_admin_command_wire(uuid,text,text,uuid,uuid,jsonb);
drop function atum.company_workspace_command_v11(uuid,text,uuid,jsonb);
alter function atum.company_workspace_command_v11_pre_0389(uuid,text,uuid,jsonb) rename to company_workspace_command_v11;
drop function atum_private.company_invitation_create_matrix_user(uuid,uuid,jsonb);
drop function atum_private.company_resolve_matrix_user(uuid,text);
drop function atum.company_workspace_list_v18(uuid,text,uuid,uuid,integer,timestamptz,uuid,integer);
drop function atum.company_admin_command(uuid,text,uuid,uuid,jsonb);
drop function atum_private.company_admin_result_v110(jsonb);
drop function atum_private.company_invitation_v110(jsonb);
drop function atum_private.company_invitations_v13(jsonb);
alter function atum.company_workspace_list_v18_pre_0389(uuid,text,uuid,uuid,integer,timestamptz,uuid,integer)
  rename to company_workspace_list_v18;
alter function atum.company_admin_command_pre_0389(uuid,text,uuid,uuid,jsonb) rename to company_admin_command;
revoke all on function atum.company_admin_command(uuid,text,uuid,uuid,jsonb),
  atum.company_workspace_command_v11(uuid,text,uuid,jsonb),
  atum.company_workspace_list_v18(uuid,text,uuid,uuid,integer,timestamptz,uuid,integer)
  from public,anon,authenticated;
grant execute on function atum.company_admin_command(uuid,text,uuid,uuid,jsonb),
  atum.company_workspace_command_v11(uuid,text,uuid,jsonb),
  atum.company_workspace_list_v18(uuid,text,uuid,uuid,integer,timestamptz,uuid,integer)
  to service_role;

alter table atum_private.company_invitation_attempts alter column target_handle set not null;

commit;
