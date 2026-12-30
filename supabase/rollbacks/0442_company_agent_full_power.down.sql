-- Drain native callers before rollback. Populated native evidence prevents rollback.
begin;
set local lock_timeout='10s';
lock table atum_private.company_agent_native_tasks in access exclusive mode;
do $$ begin
 if exists(select 1 from atum_private.company_agent_native_tasks)
   or exists(select 1 from atum_private.agent_home_tombstones where native_witness is not null) then
  raise exception '0442 rollback refused: retain native homes and journals; roll back callers only';
 end if;
end $$;
-- Restore the exact 0441 function, including ownerLanguage and its grants.
drop function atum.cloud_controller_assignments(uuid,text,bigint);
alter function atum.cloud_controller_assignments_pre_0442(uuid,text,bigint) rename to cloud_controller_assignments;
grant execute on function atum.cloud_controller_assignments(uuid,text,bigint) to service_role;
drop trigger company_agent_retire_0442 on atum_private.company_private_cos_pairs;
drop function atum_private.company_agent_retire_0442();
drop function atum_private.company_agent_completion_home(uuid);
alter table atum_private.company_ai_outbox_commits drop column native_home;
alter table atum_private.agent_home_tombstones drop column native_witness;
-- Restore the delegate actually replaced, retaining 0404's wrapper when present.
do $$ begin
  if to_regprocedure('atum_private.company_private_cos_controller_pre_0442(uuid,text,uuid,text,jsonb)') is not null then
    drop function atum_private.company_private_cos_controller_pre_0404(uuid,text,uuid,text,jsonb);
    alter function atum_private.company_private_cos_controller_pre_0442(uuid,text,uuid,text,jsonb)
      rename to company_private_cos_controller_pre_0404;
  else
    drop function atum.company_private_cos_controller(uuid,text,uuid,text,jsonb);
    alter function atum.company_private_cos_controller_pre_0442(uuid,text,uuid,text,jsonb) rename to company_private_cos_controller;
    grant execute on function atum.company_private_cos_controller(uuid,text,uuid,text,jsonb) to service_role;
  end if;
end $$;
drop function atum.company_ai_agent(uuid,text,uuid,jsonb);
alter function atum.company_ai_agent_pre_0442(uuid,text,uuid,jsonb) rename to company_ai_agent;
grant execute on function atum.company_ai_agent(uuid,text,uuid,jsonb) to service_role;
drop function atum.agent_home_erase(uuid,uuid,jsonb);
alter function atum.agent_home_erase_pre_0442(uuid,uuid,jsonb) rename to agent_home_erase;
grant execute on function atum.agent_home_erase(uuid,uuid,jsonb) to service_role;
drop function atum.company_agent_home(uuid,text,uuid,jsonb);
drop function atum.company_agent_native_dispatch(uuid,text,uuid,uuid,uuid);
drop function atum.cloud_model_grant_check(text,uuid,text);
alter function atum_private.cloud_model_grant_check_pre_0442(text,uuid,text) rename to cloud_model_grant_check;
alter function atum_private.cloud_model_grant_check(text,uuid,text) set schema atum;
grant execute on function atum.cloud_model_grant_check(text,uuid,text) to ledger_service;
drop function atum.matrix_store_cloud_model_binding(text,uuid,text);
alter function atum.matrix_store_cloud_model_binding_pre_0442(text,uuid,text) rename to matrix_store_cloud_model_binding;
grant execute on function atum.matrix_store_cloud_model_binding(text,uuid,text) to ledger_service;
drop function atum_private.company_agent_home_projection(atum_private.company_agent_homes,atum_private.company_agent_home_leases);
drop function atum_private.company_agent_token();
drop table atum_private.company_agent_home_requests,atum_private.company_agent_native_tasks,
 atum_private.company_agent_home_leases,atum_private.company_agent_homes,atum_private.company_agent_audiences;
notify pgrst,'reload schema';
commit;
