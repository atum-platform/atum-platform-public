begin;
set local lock_timeout='10s';
do $$ begin
 if exists(select 1 from atum_private.agent_runtime where mac_jobs_generation>0 or mac_jobs_export is not null)
  or exists(select 1 from atum_private.cloud_occurrences where mac_expiry_receipt is not null)
 then raise exception '0469 rollback refused: cutover or expiry evidence remains'; end if;
end $$;
drop trigger mac_jobs_arm_guard on atum_private.agent_job_arms;
drop trigger mac_jobs_occurrence_guard on atum_private.cloud_occurrences;
drop trigger mac_jobs_projection_guard on atum_private.agent_jobs;
drop trigger mac_jobs_publication_guard on atum_private.agent_home_publication_outbox;
drop function atum.mac_jobs_cutover_reverse_begin(uuid,uuid,bigint);
drop function atum.mac_jobs_cutover_export(uuid,uuid,bigint,boolean);
drop function atum.mac_jobs_cutover_fence(uuid,uuid,bigint,boolean);
drop function atum_private.mac_jobs_manifest(uuid,uuid,bigint);
drop function atum_private.mac_jobs_write_guard();
drop function atum_private.agent_job_arm_reconcile(text);
alter function atum_private.agent_job_arm_reconcile_pre_0469(text) rename to agent_job_arm_reconcile;
create or replace function atum_private.mac_job_publication_expire(p_limit integer default 100) returns integer language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare candidate record; v_count integer:=0; v_now timestamptz:=clock_timestamp();
begin
  if p_limit is null or p_limit not between 1 and 1000 then
    perform atum_private.cloud_fail('cloud_invalid');
  end if;
  for candidate in
    select occurrence.id
    from atum_private.cloud_occurrences occurrence
    join atum.matrix_executors executor on executor.id=occurrence.executor and executor.kind='local'
    join atum_private.cloud_invocation_outcomes settlement on settlement.invocation=occurrence.id
      and settlement.outcome='answered' and settlement.settled_at<=v_now-interval '25 hours'
    where occurrence.kind='scheduled'
      and occurrence.placement_authority is not null
      and occurrence.state='completed' and occurrence.outcome='answered'
      and occurrence.published_event is null and occurrence.expires_at<=v_now
      -- Never rewrite a typed receipt (0353 stores it once; a different one conflicts).
      and occurrence.outcome_stage is null
      and occurrence.delivery_disposition is distinct from 'silent'
      -- Native sweeps already stage this outbox before completion. Keep the same
      -- exclusion for any future scheduled producer that adopts that atomic model.
      and not exists(select 1 from atum_private.agent_home_publication_outbox publication
        where publication.operation_kind='job' and publication.operation_id=occurrence.id)
    order by occurrence.expires_at,occurrence.id
    limit p_limit for update of occurrence skip locked
  loop
    -- Preserve the original compute settlement time and financial settlement. The
    -- uncertainty is about delivery, not whether the completed work consumed funds.
    update atum_private.cloud_invocation_outcomes
      set outcome='uncertain'
      where invocation=candidate.id and outcome='answered';
    update atum_private.cloud_occurrences set
      outcome='uncertain',outcome_stage='delivery',outcome_code='delivery_failed',
      outcome_retryable=false,outcome_disposition='uncertain',sweep_failure_code=null,
      updated_at=v_now
      where id=candidate.id and state='completed' and outcome='answered'
        and published_event is null and outcome_stage is null;
    if found then v_count:=v_count+1; end if;
  end loop;
  return v_count;
end $fn$;
alter table atum_private.cloud_occurrences drop column mac_expiry_receipt;
alter table atum_private.agent_runtime drop column mac_jobs_generation,drop column mac_jobs_closed,drop column mac_jobs_export;
commit;
