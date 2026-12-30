-- 0667: Raise Mission Control Synapse freshness threshold from 3 minutes to 15 minutes
-- (matching the 5-minute activity collector timer) and allow 'synapse' in
-- atum.admin_mc_monitor_watermark(text) so ledger_monitor can alert on a stale collector
-- without any new table privileges.
--
-- Security & contract preservation:
--   - atum.admin_mc_freshness(): preserves signature, SECURITY DEFINER,
--     search_path = pg_catalog, pg_temp, all 5 keys/labels, non-Synapse thresholds
--     (watchdog 10 minutes, cloudflare 3 hours), and service_role-only EXECUTE ACL.
--   - atum.admin_mc_monitor_watermark(text): preserves signature, SECURITY DEFINER,
--     search_path = pg_catalog, pg_temp, and ledger_monitor-only EXECUTE ACL; returns
--     only through_at (timestamptz, zero PII or row data) for 'cloudflare', 'sentry',
--     and 'synapse'.
--   - Zero new table grants or client-facing policies.

begin;
set local lock_timeout = '5s';

do $$
begin
  if (select md5(prosrc) from pg_proc
       where oid = 'atum.admin_mc_freshness()'::regprocedure)
     is distinct from '5d8a47c481bcd2856ad7b7954789b1b3' then
    raise exception '0667 predecessor drift: atum.admin_mc_freshness()';
  end if;
  if (select md5(prosrc) from pg_proc
       where oid = 'atum.admin_mc_monitor_watermark(text)'::regprocedure)
     is distinct from 'ddc5ad47b6f56a9f92d50693e0d964f4' then
    raise exception '0667 predecessor drift: atum.admin_mc_monitor_watermark(text)';
  end if;
end $$;

create or replace function atum.admin_mc_freshness() returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select jsonb_build_object(
    'counts', atum_private.admin_mc_source('synapse','Synapse, Atum receipts, people and wallet ledger',interval '15 minutes'),
    'people', atum_private.admin_mc_source('synapse','Synapse, Atum receipts, people and wallet ledger',interval '15 minutes'),
    'activity', atum_private.admin_mc_source('synapse','Synapse and Atum activity receipts',interval '15 minutes'),
    'incidents', atum_private.admin_mc_source('watchdog','Atum watchdog',interval '10 minutes'),
    'releases', atum_private.admin_mc_source('cloudflare','Cloudflare edge request analytics',interval '3 hours'))
$$;

revoke all on function atum.admin_mc_freshness()
  from public, anon, authenticated, service_role, ledger_monitor, ledger_service, atum_drive_ingress, atum_admin_activity_collector;
grant execute on function atum.admin_mc_freshness() to service_role;

create or replace function atum.admin_mc_monitor_watermark(p_source text) returns timestamptz
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select through_at from atum_private.admin_mc_watermarks
  where source=p_source and p_source in ('cloudflare','sentry','synapse')
$$;

revoke all on function atum.admin_mc_monitor_watermark(text)
  from public, anon, authenticated, service_role, ledger_monitor, ledger_service, atum_drive_ingress, atum_admin_activity_collector;
grant execute on function atum.admin_mc_monitor_watermark(text) to ledger_monitor;

commit;
