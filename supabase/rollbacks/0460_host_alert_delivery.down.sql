begin;
do $$ begin if exists(select 1 from atum_private.host_alert_deliveries) then raise exception '0460 rollback requires empty delivery receipts'; end if; end $$;
drop function atum.host_alert_monitor_lock(),atum.host_alert_monitor_pending(),atum.host_alert_monitor_sent(uuid,text,jsonb);
drop table atum_private.host_alert_deliveries,atum_private.host_alert_monitor_config;
commit;
