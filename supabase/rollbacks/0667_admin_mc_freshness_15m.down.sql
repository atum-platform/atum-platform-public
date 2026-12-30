-- Rollback 0667: restore the 0567 bodies of atum.admin_mc_freshness() (3-minute Synapse
-- threshold) and atum.admin_mc_monitor_watermark(text) ('cloudflare' and 'sentry' only).
-- Refuses any body other than 0667's or 0567's predecessor.
-- Rollback order: restore the 1-minute atum-admin-activity.timer first, then apply this down file.

begin;
set local lock_timeout = '5s';

do $$
begin
  if (select md5(prosrc) from pg_proc
       where oid = 'atum.admin_mc_freshness()'::regprocedure)
     not in ('a52927fd7886bebce937a0a91d683989', '5d8a47c481bcd2856ad7b7954789b1b3') then
    raise exception '0667 rollback refused: atum.admin_mc_freshness() is not the 0667 or 0567 body';
  end if;
  if (select md5(prosrc) from pg_proc
       where oid = 'atum.admin_mc_monitor_watermark(text)'::regprocedure)
     not in ('bdfe51700c1d8b3302fc3070d1f85a44', 'ddc5ad47b6f56a9f92d50693e0d964f4') then
    raise exception '0667 rollback refused: atum.admin_mc_monitor_watermark(text) is not the 0667 or 0567 body';
  end if;
end $$;

create or replace function atum.admin_mc_freshness() returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select jsonb_build_object(
    'counts', atum_private.admin_mc_source('synapse','Synapse, Atum receipts, people and wallet ledger',interval '3 minutes'),
    'people', atum_private.admin_mc_source('synapse','Synapse, Atum receipts, people and wallet ledger',interval '3 minutes'),
    'activity', atum_private.admin_mc_source('synapse','Synapse and Atum activity receipts',interval '3 minutes'),
    'incidents', atum_private.admin_mc_source('watchdog','Atum watchdog',interval '10 minutes'),
    'releases', atum_private.admin_mc_source('cloudflare','Cloudflare edge request analytics',interval '3 hours'))
$$;

revoke all on function atum.admin_mc_freshness()
  from public, anon, authenticated, service_role, ledger_monitor, ledger_service, atum_drive_ingress, atum_admin_activity_collector;
grant execute on function atum.admin_mc_freshness() to service_role;

create or replace function atum.admin_mc_monitor_watermark(p_source text) returns timestamptz
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select through_at from atum_private.admin_mc_watermarks
  where source=p_source and p_source in ('cloudflare','sentry')
$$;

revoke all on function atum.admin_mc_monitor_watermark(text)
  from public, anon, authenticated, service_role, ledger_monitor, ledger_service, atum_drive_ingress, atum_admin_activity_collector;
grant execute on function atum.admin_mc_monitor_watermark(text) to ledger_monitor;

commit;
