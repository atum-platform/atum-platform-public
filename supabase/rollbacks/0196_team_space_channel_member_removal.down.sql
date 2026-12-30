-- Restore the prior C1 entry point without deleting any revocation evidence.
begin;
revoke all on function atum.company_workspace_command(uuid,text,uuid,jsonb)
  from public,anon,authenticated,service_role;
drop function if exists atum.company_workspace_command(uuid,text,uuid,jsonb);
alter function atum.company_workspace_command_v1(uuid,text,uuid,jsonb)
  rename to company_workspace_command;
revoke all on function atum.company_workspace_command(uuid,text,uuid,jsonb)
  from public,anon,authenticated,service_role;
grant execute on function atum.company_workspace_command(uuid,text,uuid,jsonb)
  to service_role;
revoke all on atum_private.company_member_removal_channels
  from public,anon,authenticated,service_role,ledger_service;
commit;
