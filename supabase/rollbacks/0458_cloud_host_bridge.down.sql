-- Inert-state rollback only. A receipt, lease or alert is recovery evidence.
begin;
do $$ begin
 if exists(select 1 from atum_private.host_start_receipts)
 or exists(select 1 from atum_private.host_runtime_leases)
 or exists(select 1 from atum_private.host_alerts) then
 raise exception '0458 rollback refused: host records exist'; end if;
end $$;
drop trigger host_bridge_transition_gate on atum_private.agent_runtime;
drop function atum_private.host_bridge_transition_gate();
drop function atum.host_bridge_start(uuid,uuid,text,uuid,uuid,text,bigint,uuid);
drop function atum.host_bridge_lease(uuid,uuid,text,uuid,uuid,bigint,uuid,text);
drop function atum.host_bridge_stop(uuid,uuid,text,uuid,uuid,bigint);
drop function atum.host_alert_record(uuid,uuid,text,uuid,uuid,text,timestamptz,boolean);
drop function atum_private.host_bridge_binding(uuid,uuid,text,uuid,uuid);
drop table atum_private.host_start_receipts,atum_private.host_runtime_leases,atum_private.host_alerts;
commit;
