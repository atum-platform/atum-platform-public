-- Drain fallback turns before rollback; never turn a managed token back into a subscription token.
begin;
do $$ begin
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.matrix_model_apply_grant(jsonb,uuid)'))) is distinct from '4752701226b028ad473793cd808d53df' then raise exception '0433 rollback wrapper drift'; end if;
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.agent_hire_pre_cloud_admission_reserve(uuid,uuid,jsonb,text,bigint,integer)'))) is distinct from '19857be287bf77f3e8d27d24be7ff990' then raise exception '0433 rollback admission drift'; end if;
  if exists(select 1 from atum.cloud_admission_reservations where state='open' and subscription_fallback_reason is not null) then
    raise exception '0433 rollback requires drained fallback reservations';
  end if;
end $$;
drop function atum.cloud_controller_model_fallback(uuid,text,uuid,jsonb);
drop function atum_private.matrix_model_apply_grant(jsonb,uuid);
alter function atum_private.matrix_model_apply_grant_pre_0433(jsonb,uuid) rename to matrix_model_apply_grant;
drop function atum_private.matrix_model_apply_managed_fallback(jsonb,uuid,text);
drop function atum_private.agent_hire_pre_cloud_admission_reserve(uuid,uuid,jsonb,text,bigint,integer);
alter function atum_private.subscription_admission_pre_0433(uuid,uuid,jsonb,text,bigint,integer)
 rename to agent_hire_pre_cloud_admission_reserve;
-- Keep historical reservation audit evidence across rollback.
commit;
