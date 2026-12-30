-- Roll application code back before dropping its service-only status propagation seam.
-- Existing suspensions and 0153's executor tombstones remain withdrawn; no auto-restore.
begin;
drop function atum.matrix_app_provider_mas_binding(uuid,uuid,uuid);
drop function atum.matrix_executor_mas_binding(uuid,uuid,uuid,uuid,boolean);
drop function atum.matrix_suspend_mas_participant(uuid,uuid,text,text);
commit;
