begin;
do $$ begin
  if exists(select 1 from atum_private.agent_job_arms where sweep_admission is not null) then
    raise exception '0382 rollback refused: retained sweep recovery evidence exists';
  end if;
end $$;

drop function atum.cloud_controller_agent_sweep(uuid,text,uuid,jsonb);
alter function atum.cloud_controller_agent_sweep_pre_0382(uuid,text,uuid,jsonb) rename to cloud_controller_agent_sweep;
grant execute on function atum.cloud_controller_agent_sweep(uuid,text,uuid,jsonb) to service_role;
drop function atum.cloud_controller_agent_sweep_v2(uuid,text,uuid,jsonb,jsonb,bigint);
alter function atum.cloud_controller_agent_sweep_v2_pre_0382(uuid,text,uuid,jsonb,jsonb,bigint) rename to cloud_controller_agent_sweep_v2;
grant execute on function atum.cloud_controller_agent_sweep_v2(uuid,text,uuid,jsonb,jsonb,bigint) to service_role;
drop function atum_private.agent_sweep_recover(uuid,text,uuid,jsonb);
drop function atum_private.agent_sweep_recovery_record(uuid,jsonb,jsonb);
alter table atum_private.agent_job_arms drop column sweep_admission,drop column sweep_home_id,drop column sweep_home_epoch;
commit;
