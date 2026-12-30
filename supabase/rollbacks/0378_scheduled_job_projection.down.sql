begin;
set local lock_timeout='10s';

-- N3 has no writer other than the routine projection. A future migration that
-- arms or creates another source kind must replace this rollback and refuse.
do $guard$
begin
  if exists(select 1 from atum_private.agent_jobs
      where source_kind<>'routine' or execution_generation<>0 or clock_state<>'projection_only')
  then raise exception 'unsafe_0378_rollback: native job execution or another source exists'; end if;
end $guard$;

drop trigger if exists agent_routine_job_projection_delete on atum_private.agent_routines;
drop trigger if exists agent_routine_job_projection on atum_private.agent_routines;
drop trigger if exists agent_routine_seed_job_provenance on atum_private.agent_routine_seeds;
drop trigger if exists agent_routine_import_job_provenance on atum_private.agent_routine_import_items;
drop function if exists atum.cloud_controller_agent_job_definition(uuid,uuid,text,jsonb);
drop function if exists atum.cloud_controller_agent_jobs(uuid,uuid,text);
drop function if exists atum_private.agent_job_runtime_json(atum_private.agent_jobs);
drop function if exists atum_private.agent_job_definition_json(atum_private.agent_job_definitions);
drop function if exists atum_private.agent_job_project_trigger();
drop function if exists atum_private.agent_job_provenance_trigger();
drop function if exists atum_private.agent_job_project(atum_private.agent_routines);
drop function if exists atum_private.agent_job_definition_digest(text,bigint,jsonb,jsonb);
drop function if exists atum_private.agent_job_atum_extension(atum_private.agent_routines);
drop function if exists atum_private.agent_job_native_definition(atum_private.agent_routines);
drop function if exists atum_private.agent_job_native_schedule(jsonb);
drop table if exists atum_private.agent_job_definitions;
drop table if exists atum_private.agent_jobs;

commit;
