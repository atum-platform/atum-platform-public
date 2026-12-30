-- Rollback for 0178_cloud_workspace_transactions.sql (Drive workspace transactions).
-- Restores 0161's task-file body as atum.cloud_controller_file_operation (moved back, unchanged)
-- with its 0161 grants, and drops the workspace grants, tasks and artifacts with their functions.
-- Drive folders the broker created and files it placed stay in the owners' Drives: they are the
-- owners' files, never part of this schema.
begin;
drop function atum.cloud_controller_file_operation(uuid,text,uuid,jsonb);
alter function atum_private.cloud_task_file_operation(uuid,text,uuid,jsonb) set schema atum;
alter function atum.cloud_task_file_operation(uuid,text,uuid,jsonb) rename to cloud_controller_file_operation;
revoke all on function atum.cloud_controller_file_operation(uuid,text,uuid,jsonb) from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.cloud_controller_file_operation(uuid,text,uuid,jsonb) to service_role;

drop function atum.cloud_workspace_grant_request(uuid,jsonb);
drop function atum.cloud_workspace_grant_revoke(uuid,jsonb);
drop function atum_private.cloud_workspace_operation(uuid,text,uuid,jsonb);
drop function atum_private.cloud_workspace_grant_json(atum_private.cloud_workspace_grants);
drop function atum_private.cloud_workspace_denied(text);
drop function atum_private.cloud_workspace_etag_valid(jsonb);
drop function atum_private.cloud_workspace_resource_valid(jsonb,text);
drop function atum_private.cloud_workspace_excluded(text);
drop function atum_private.cloud_workspace_path_valid(jsonb);
drop function atum_private.cloud_workspace_folder(text,uuid);
drop table atum_private.cloud_workspace_artifacts;
drop table atum_private.cloud_workspace_tasks;
drop table atum_private.cloud_workspace_grants;
commit;
