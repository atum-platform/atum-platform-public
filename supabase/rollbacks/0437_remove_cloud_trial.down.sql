-- Rollback for 0437_remove_cloud_trial.sql.
--
-- This restores the predecessor functions and cron job name. It deliberately does
-- not re-enable an offer, reopen an ended trial, undo wallet opt-in rows or fabricate
-- unused trial value. Those data changes represent an owner-authorized commercial
-- transition and can only be reversed by a new forward migration with an explicit
-- offer and grant decision.
begin;
set local lock_timeout='10s';

do $$
begin
  if to_regprocedure('atum.cloud_entitlement_pre_0437(uuid)') is null
    or to_regprocedure('atum.cloud_status_pre_0437(uuid)') is null
    or to_regprocedure('atum.cloud_trial_decide_pre_0437(uuid,uuid,text,integer,integer)') is null
    or to_regprocedure('atum.cloud_wallet_funding_set_pre_0437(uuid,uuid,boolean)') is null
    or to_regprocedure('atum_private.cloud_admission_reserve_pre_0437(uuid,uuid,jsonb,text,bigint,integer)') is null
    or to_regprocedure('atum_private.matrix_preferred_executor_pre_0437(uuid,uuid,text)') is null then
    raise exception '0437 rollback refused: predecessor function is missing';
  end if;
end $$;

drop function atum_private.matrix_preferred_executor(uuid,uuid,text);
alter function atum_private.matrix_preferred_executor_pre_0437(uuid,uuid,text)
  rename to matrix_preferred_executor;
drop function atum.cloud_entitlement(uuid);
alter function atum.cloud_entitlement_pre_0437(uuid) rename to cloud_entitlement;
drop function atum.cloud_status(uuid);
alter function atum.cloud_status_pre_0437(uuid) rename to cloud_status;
drop function atum.cloud_trial_decide(uuid,uuid,text,integer,integer);
alter function atum.cloud_trial_decide_pre_0437(uuid,uuid,text,integer,integer)
  rename to cloud_trial_decide;
drop function atum.cloud_wallet_funding_set(uuid,uuid,boolean);
alter function atum.cloud_wallet_funding_set_pre_0437(uuid,uuid,boolean)
  rename to cloud_wallet_funding_set;
drop function atum_private.agent_hire_pre_cloud_admission_reserve(
  uuid,uuid,jsonb,text,bigint,integer);
alter function atum_private.cloud_admission_reserve_pre_0437(
  uuid,uuid,jsonb,text,bigint,integer)
  rename to agent_hire_pre_cloud_admission_reserve;

grant execute on function atum.cloud_entitlement(uuid),atum.cloud_status(uuid),
  atum.cloud_trial_decide(uuid,uuid,text,integer,integer),
  atum.cloud_wallet_funding_set(uuid,uuid,boolean) to service_role;

alter table atum_private.cloud_compute_billing_settings
  drop constraint cloud_compute_billing_settings_wallet_only_0437;

do $$ declare v_job bigint;
begin
  if to_regclass('cron.job') is not null and to_regprocedure('cron.schedule(text,text,text)') is not null then
    for v_job in select jobid from cron.job
      where jobname in ('atum-cloud-admission-expiry','atum-cloud-wallet-admission-expiry')
    loop perform cron.unschedule(v_job);end loop;
    perform cron.schedule('atum-cloud-admission-expiry','* * * * *',
      'select atum.cloud_admission_expire(100)');
  end if;
end $$;

notify pgrst,'reload schema';
commit;
