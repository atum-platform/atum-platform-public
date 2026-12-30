begin;
set local lock_timeout='10s';
drop function if exists atum.company_admin_command_policy_v13(uuid,text,uuid,uuid,jsonb);
drop function if exists atum.company_member_add_email_v112(uuid,uuid,uuid,text,bytea,integer,uuid,text,bytea,bytea,text);
drop function if exists atum.company_member_add_v112(uuid,uuid,jsonb);
drop function if exists atum_private.company_member_add_finish(uuid,uuid,uuid,uuid,jsonb,jsonb);
drop function if exists atum_private.company_member_add_begin(uuid,uuid,uuid,jsonb);
drop function if exists atum_private.company_member_add_budget(uuid);
-- Restore the 0408 body and ACL exactly as it was before the lock-order wrapper.
drop function if exists atum.company_email_invitation_create(uuid,uuid,uuid,bytea,integer,text,uuid,text,bytea,bytea,text);
alter function atum.company_email_invitation_create_pre_0409(uuid,uuid,uuid,bytea,integer,text,uuid,text,bytea,bytea,text)
  rename to company_email_invitation_create;
revoke all on function atum.company_email_invitation_create(uuid,uuid,uuid,bytea,integer,text,uuid,text,bytea,bytea,text)
  from public,anon,authenticated;
grant execute on function atum.company_email_invitation_create(uuid,uuid,uuid,bytea,integer,text,uuid,text,bytea,bytea,text)
  to service_role;
drop function if exists atum.company_member_add_readiness_v112(uuid,uuid);
drop function if exists atum_private.company_can_direct_add(uuid,uuid);
alter table atum_private.company_workspaces drop column if exists company_direct_add_policy;
commit;
