-- Rollback of 0236: restore 0226's wrapper as atum.cloud_controller_invocation, drop the term
-- trigger and both logs, unschedule and drop their retention, drop atum.cloud_health() and take back
-- ledger_monitor's schema usage.
-- The two logs hold counters only (no content) and are lost, which only blinds the alarms.
--
-- Roll the Shell back AFTER this (or leave it: it accepts the committed denial envelope and
-- never needs the migration). A repeated rollback is a no-op. A wrapper that is not 0236's own
-- is never overwritten: the rollback refuses with unsafe_0236_rollback.
begin;
set local lock_timeout = '5s';

do $$
declare v_applied boolean := to_regprocedure('atum_private.cloud_controller_invocation_pre_0236(uuid,jsonb)') is not null;
begin
  if not v_applied then
    -- Already rolled back (or never applied): leave the wrapper alone, remove only leftovers.
    drop function if exists atum.cloud_health();
    if to_regclass('cron.job') is not null and to_regprocedure('cron.unschedule(bigint)') is not null then
      perform cron.unschedule(j.jobid) from cron.job j where j.jobname = 'atum-cloud-health-retention';
    end if;
    drop function if exists atum_private.cloud_health_retention(integer);
    return;
  end if;
  if md5((select prosrc from pg_proc where oid = to_regprocedure('atum.cloud_controller_invocation(uuid,jsonb)')))
      is distinct from '99679403017e75bd063203cccd23b613'
    or md5((select prosrc from pg_proc where oid = to_regprocedure('atum_private.cloud_controller_invocation_pre_0236(uuid,jsonb)')))
      is distinct from '301e346f0801f991e81d486392b02d95' then
    raise exception 'unsafe_0236_rollback: the invocation wrapper or its predecessor is not the reviewed body';
  end if;
  if to_regclass('cron.job') is not null and to_regprocedure('cron.unschedule(bigint)') is not null then
    perform cron.unschedule(j.jobid) from cron.job j where j.jobname = 'atum-cloud-health-retention';
  end if;
  drop function if exists atum_private.cloud_health_retention(integer);
  drop trigger if exists matrix_lease_term_insert on atum_private.matrix_executor_leases;
  drop trigger if exists matrix_lease_term_change on atum_private.matrix_executor_leases;
  drop function if exists atum_private.matrix_lease_term_record();
  drop table if exists atum_private.matrix_lease_term_log;
  drop table if exists atum_private.cloud_admission_denial_log;
  drop function atum.cloud_controller_invocation(uuid, jsonb);
  alter function atum_private.cloud_controller_invocation_pre_0236(uuid, jsonb) rename to cloud_controller_invocation;
  alter function atum_private.cloud_controller_invocation(uuid, jsonb) set schema atum;
  revoke all on function atum.cloud_controller_invocation(uuid, jsonb)
    from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;
  grant execute on function atum.cloud_controller_invocation(uuid, jsonb) to service_role;
  drop function if exists atum.cloud_health();
  revoke usage on schema atum from ledger_monitor;
end $$;

commit;
