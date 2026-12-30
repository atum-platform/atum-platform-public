-- 0308: cloud seats used and seats available, for the "seats used >= 25" alarm (owner decision 2026-10-25: stay at 30
-- seats on the 16 GiB executor, alert at 25 used).
--
-- atum.cloud_seats() is one STABLE, read-only function returning a flat jsonb of two COUNTS (no identifier, no name):
--   used      the cloud enrollments that hold a seat on an active, unretired controller -- exactly what admission counts
--             (0159 atum.cloud_enrollment_begin: state not in ('revoking','revoked'))
--   capacity  the sum of those controllers' atum_private.cloud_controllers.capacity
-- The atum-monitor Lambda (infra/aws/monitoring) reads it with the same read-only ledger_monitor login that reads
-- atum.cloud_health() (0236) and publishes CloudSeatsUsed / CloudSeatsCapacity to Atum/CloudHealth, where
-- infra/aws/prod/cloud-health.tf alarms at 25. It is a separate function on purpose: cloud_health()'s profile is checked
-- field by field and one missing key would fail every cloud alarm's heartbeat; the monitor reads seats on its own, so this
-- migration and the Lambda can be deployed in either order (an unreadable seat count only skips the seat metrics).
--
-- Grants: ledger_monitor only (USAGE on schema atum is 0236's grant, repeated harmlessly). No table privilege is added.
-- Rollback: supabase/rollbacks/0308_cloud_seats.down.sql.
begin;
set local lock_timeout = '5s';

do $$
begin
  if to_regprocedure('atum.cloud_seats()') is not null then
    raise exception '0308 refused: atum.cloud_seats already exists';
  end if;
  if not exists (select 1 from pg_roles where rolname = 'ledger_monitor') then
    raise exception '0308 refused: the ledger_monitor role is missing (0143)';
  end if;
end $$;

create function atum.cloud_seats() returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select jsonb_build_object(
    'profile', 'atum.cloud-seats/1',
    'used', (select count(*) from atum_private.cloud_enrollments e
               join atum_private.cloud_controllers c on c.id = e.controller
              where c.active and c.retired_at is null and e.state not in ('revoking', 'revoked')),
    'capacity', (select coalesce(sum(c.capacity), 0) from atum_private.cloud_controllers c
                  where c.active and c.retired_at is null))
$$;

comment on function atum.cloud_seats() is
  'Read-only seat counts for the seats alarm (launch capacity 2026-10-25). Counts only: no identifier, name or content.';
revoke all on function atum.cloud_seats()
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;
grant usage on schema atum to ledger_monitor;
grant execute on function atum.cloud_seats() to ledger_monitor;

commit;
