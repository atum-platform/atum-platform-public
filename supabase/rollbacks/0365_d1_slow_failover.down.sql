-- Operational rollback for D1 automation. Refuse after automatic or owner-policy
-- effects exist; those records require an operator-reviewed forward repair.
begin;
set local lock_timeout='10s';

do $guard$
begin
  if exists(select 1 from atum_private.agent_home_moves where intent='automatic_failover')
    or exists(select 1 from atum_private.agent_home_failover_observations)
    or exists(select 1 from atum_private.agent_home_owner_requests where operation='fallback_order') then
    raise exception '0365 rollback refused: D1 failover or owner-policy effects exist';
  end if;
end
$guard$;

do $schedule$
declare v_job bigint;
begin
  if to_regclass('cron.job') is not null then
    select jobid into v_job from cron.job where jobname='atum-agent-home-failover' limit 1;
    if v_job is not null then perform cron.unschedule(v_job); end if;
  end if;
end
$schedule$;

drop trigger if exists agent_home_automatic_commit_guard on atum_private.agent_home_placements;
drop function if exists
  atum_private.agent_home_automatic_commit_guard(),
  atum.agent_home_failover_sweep(integer),
  atum_private.agent_home_failover_next(
    atum_private.agent_home_placements,atum_private.agent_home_policies),
  atum_private.agent_home_failover_destination_eligible(
    atum_private.agent_home_placements,atum_private.agent_home_policies,jsonb),
  atum_private.agent_home_failover_pending_basis(uuid),
  atum.agent_home_owner_fallback_order(uuid,uuid,jsonb),
  atum_private.agent_home_fallback_order_backfill(),
  atum_private.agent_home_fallback_order_from_execution(uuid,uuid,boolean);

drop function atum.agent_home_archive_import_prepare(uuid,uuid,uuid);
alter function atum_private.agent_home_archive_import_prepare_pre_0365(uuid,uuid,uuid)
  rename to agent_home_archive_import_prepare;
alter function atum_private.agent_home_archive_import_prepare(uuid,uuid,uuid) set schema atum;

drop function atum.agent_home_owner_move_request(uuid,uuid,jsonb);
alter function atum_private.agent_home_owner_move_request_pre_0365(uuid,uuid,jsonb)
  rename to agent_home_owner_move_request;
alter function atum_private.agent_home_owner_move_request(uuid,uuid,jsonb) set schema atum;

grant execute on function
  atum.agent_home_archive_import_prepare(uuid,uuid,uuid),
  atum.agent_home_owner_move_request(uuid,uuid,jsonb)
  to service_role;

drop table atum_private.agent_home_failover_observations;
alter table atum_private.agent_home_policies drop column failover_mode;
alter table atum_private.agent_home_owner_requests
  drop constraint agent_home_owner_requests_operation_check;
alter table atum_private.agent_home_owner_requests
  add constraint agent_home_owner_requests_operation_check
    check(operation in ('request','cancel','model_choice'));

commit;
