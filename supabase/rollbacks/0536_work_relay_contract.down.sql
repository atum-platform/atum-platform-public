-- Gate-side operations must be drained by the coordinator before rollout rollback.
-- Keeps the ordinary Atum choice and its revision; drops only the optional relay selection.
begin;
set local lock_timeout='5s';
drop function atum.agent_runtime_work_selection(text);
drop function atum.device_service_work_sync_pull_13(uuid,jsonb);
drop function atum.device_service_work_selection_set(uuid,jsonb);
drop trigger work_selection_clear on atum_private.matrix_model_choices;
drop function atum_private.work_selection_clear();
alter table atum_private.matrix_model_choices drop column work_selection;
commit;
