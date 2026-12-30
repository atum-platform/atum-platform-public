begin;
drop function atum.company_admin_command_policy_v11(uuid,text,uuid,uuid,jsonb);
drop function atum.company_channel_command_v15(uuid,uuid,uuid,jsonb);
alter function atum.company_channel_command_v15_pre_0402(uuid,uuid,uuid,jsonb) rename to company_channel_command_v15;
grant execute on function atum.company_channel_command_v15(uuid,uuid,uuid,jsonb) to service_role;
alter table atum_private.company_workspaces drop column public_channel_membership_policy,
  drop column private_channel_membership_policy;
commit;
