-- Rolls back 0526. Drops the Work settlement reports only. A Mac keeps its queued reports (it clears one only on a 2xx), and
-- a cloud helper that cannot read a settlement stays at revoked/unknown, which the contract allows. Run with Work off.
begin;
set local lock_timeout='5s';
drop function atum.agent_runtime_work_settlements(text);
drop function atum.device_service_work_mac_settlements(uuid,jsonb);
drop table atum_private.work_settlements;
commit;
