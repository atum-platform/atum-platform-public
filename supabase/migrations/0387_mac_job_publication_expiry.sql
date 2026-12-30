-- N7a6 F9: a Mac scheduled occurrence must not remain silently `answered` when the
-- runtime completed it but crashed before enqueueing its Matrix publication.
--
-- Cloud Agent Home commits completion and its outbox row in one transaction (0182).
-- The Mac route cannot make a cross-database transaction with D1, so the existing
-- minute-level admission expiry worker closes the residual gap once the occurrence's
-- dispatch deadline has passed AND the Mac's own publication horizon has ended. The
-- desktop keeps a completed delivery durable and retries it for 24 hours from before
-- completion (atum-app apps/desktop/electron/matrix/cron-delivery.ts PENDING_TTL_MS),
-- then strands it; recovering earlier would turn a live Mac's late delivery into a
-- refused one (its completion replay would read `uncertain`). The horizon is measured
-- from the completion's own settlement time (after the desktop's start of that 24 h),
-- plus one hour of margin for Mac clock changes. The
-- occurrence remains completed (and therefore never runs again), but its execution and
-- typed delivery outcomes become `uncertain`. A late receipt is still a fact: the
-- receipt trigger reconciles that one event back to a delivered answer, while the
-- existing receipt authority rejects another event id. Both only ever touch Mac
-- (local executor) rows; cloud occurrences keep their predecessor behaviour.
-- Rollback: supabase/rollbacks/0387_mac_job_publication_expiry.down.sql.
begin;
set local lock_timeout='10s';

do $guard$
begin
  if to_regprocedure('atum_private.job_occurrence(uuid,uuid,uuid,uuid,uuid,jsonb)') is null
    or to_regprocedure('atum.matrix_agent_job_occurrence(uuid,uuid,jsonb,text,boolean)') is null
    or not exists(select 1 from pg_attribute
      where attrelid='atum_private.cloud_occurrences'::regclass
        and attname='placement_authority' and not attisdropped)
  then raise exception '0387 refused: apply 0384 Mac job occurrence authority first'; end if;
  -- Exact body on f72bd2cd. The public function is the pg_cron/operator seam; wrap it
  -- only while those reviewed bytes remain unchanged.
  if md5((select prosrc from pg_proc
      where oid=to_regprocedure('atum.cloud_admission_expire(integer)')))
      is distinct from '34efaf05e359e8eb866c201502477f0e'
  then raise exception '0387 refused: cloud admission expiry differs from f72bd2cd'; end if;
  if to_regprocedure('atum.cloud_admission_expire_pre_0387(integer)') is not null
    or to_regprocedure('atum_private.mac_job_publication_expire(integer)') is not null
    or to_regprocedure('atum_private.mac_job_publication_outcome_sync()') is not null
  then raise exception '0387 refused: F9 recovery objects already exist'; end if;
end $guard$;

create function atum_private.mac_job_publication_expire(p_limit integer default 100)
returns integer language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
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

-- Publication and expiry serialize on the occurrence row. If publication won, the
-- recovery query cannot select it. If expiry won, one eventual receipt restores the
-- delivered truth; the existing authority makes a different event id a conflict.
-- Cloud rows can legally carry the same typed receipt (agent-home/1.9 or occurrence
-- protocol 4 commit `uncertain` with delivery_failed) and still publish their outbox
-- later (0239); those keep their recorded outcome. Only a Mac row, where 0387's
-- recovery is the sole producer of this receipt, is reconciled.
create function atum_private.mac_job_publication_outcome_sync()
returns trigger language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
begin
  if old.published_event is null and new.published_event is not null
    and old.kind='scheduled' and old.placement_authority is not null
    and old.state='completed' and old.outcome='uncertain'
    and old.outcome_stage='delivery' and old.outcome_code='delivery_failed'
    and old.outcome_disposition='uncertain'
    and exists(select 1 from atum.matrix_executors executor
      where executor.id=old.executor and executor.kind='local')
  then
    new.outcome:='answered';
    new.outcome_stage:='delivery';
    new.outcome_code:='completed';
    new.outcome_retryable:=false;
    new.outcome_disposition:='delivered';
    new.sweep_failure_code:=null;
    update atum_private.cloud_invocation_outcomes
      set outcome='answered'
      where invocation=new.id and outcome='uncertain';
  end if;
  return new;
end $fn$;
create trigger mac_job_publication_outcome_sync before update of published_event
on atum_private.cloud_occurrences for each row
execute function atum_private.mac_job_publication_outcome_sync();

alter function atum.cloud_admission_expire(integer) rename to cloud_admission_expire_pre_0387;
create function atum.cloud_admission_expire(p_limit integer default 100)
returns integer language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare v_admissions integer;
begin
  v_admissions:=atum.cloud_admission_expire_pre_0387(p_limit);
  -- The live cloud admission expiry (funds, busy release) must never depend on the Mac
  -- recovery: a failure rolls back only this subtransaction and is retried next tick.
  begin
    perform atum_private.mac_job_publication_expire(p_limit);
  exception when others then
    raise warning '0387 Mac publication recovery skipped: % %',sqlstate,sqlerrm;
  end;
  -- Preserve the public seam: this count continues to mean expired admissions.
  return v_admissions;
end $fn$;

revoke all on function
  atum_private.mac_job_publication_expire(integer),
  atum_private.mac_job_publication_outcome_sync(),
  atum.cloud_admission_expire_pre_0387(integer),
  atum.cloud_admission_expire(integer)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.cloud_admission_expire(integer) to service_role;

commit;
