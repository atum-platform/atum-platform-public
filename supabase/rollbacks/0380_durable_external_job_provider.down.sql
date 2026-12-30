-- Roll back 0380 to N3's projection-only scheduler. Refuse to erase any arm that was ever claimed:
-- those rows are execution evidence and require forward reconciliation, not a blind downgrade.
begin;
set local lock_timeout='10s';

do $guard$
begin
  if to_regclass('atum_private.agent_job_arms') is null then
    raise exception '0380 rollback refused: durable job arms are absent'; end if;
  if exists(select 1 from atum_private.agent_job_arms where state in ('claimed','fired')) then
    raise exception '0380 rollback refused: claimed or fired arms require reconciliation'; end if;
end $guard$;

drop function if exists atum.cloud_controller_agent_job_fire(uuid,uuid,text,jsonb);
drop function if exists atum.cloud_controller_agent_job_reconcile(uuid,uuid,text,jsonb);
drop function if exists atum.cloud_controller_agent_routines(uuid,uuid,text);
alter function atum_private.cloud_controller_agent_routines_pre_0380(uuid,uuid,text)
  set schema atum;
alter function atum.cloud_controller_agent_routines_pre_0380(uuid,uuid,text)
  rename to cloud_controller_agent_routines;

create or replace function atum.cloud_controller_agent_jobs(
  p_controller uuid,p_executor uuid,p_credential_digest text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare a atum.assistants; v_jobs jsonb;
begin
  a:=atum_private.cloud_controller_assistant(p_controller,p_executor,p_credential_digest);
  select coalesce(jsonb_agg(atum_private.agent_job_definition_json(d)||jsonb_build_object(
      'executionGeneration',j.execution_generation,'clockState',j.clock_state,
      'runtime',atum_private.agent_job_runtime_json(j)) order by j.job_id),'[]'::jsonb)
    into v_jobs from atum_private.agent_jobs j join atum_private.agent_job_definitions d
      on d.job_id=j.job_id and d.definition_revision=j.definition_revision
        and d.definition_digest=j.definition_digest
    where j.agent=a.principal and j.owner=a.owner_principal and j.assistant=a.id
      and j.deleted_at is null;
  return jsonb_build_object('profile','atum.controller-jobs/1','agentPrincipal',a.principal,
    'legacyState',atum_private.agent_routine_legacy_state(a.principal),'jobs',v_jobs);
end $fn$;

create or replace function atum_private.agent_job_project(r atum_private.agent_routines)
returns void language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare v_job text:=atum_private.agent_routine_schedule_id(r.id); v_native jsonb;
  v_extension jsonb; v_digest text; v_prior atum_private.agent_job_definitions;
begin
  v_native:=atum_private.agent_job_native_definition(r);
  v_extension:=atum_private.agent_job_atum_extension(r);
  v_digest:=atum_private.agent_job_definition_digest(v_job,r.revision,v_native,v_extension);
  select * into v_prior from atum_private.agent_job_definitions
    where job_id=v_job and definition_revision=r.revision;
  if found and (v_prior.definition_digest<>v_digest or v_prior.native_definition<>v_native
      or v_prior.atum_extension<>v_extension) then
    if v_prior.native_definition=v_native
      and v_prior.atum_extension#>>'{creator,kind}'='user'
      and v_extension#>>'{creator,kind}' in ('system','import')
      and exists(select 1 from atum_private.agent_jobs j where j.job_id=v_job
        and j.execution_generation=0 and j.clock_state='projection_only')
    then
      update atum_private.agent_job_definitions set definition_digest=v_digest,
        atum_extension=v_extension where job_id=v_job and definition_revision=r.revision;
    else
      raise exception 'matrix_conflict' using errcode='PT409',detail='definition_revision_reused';
    end if;
  end if;
  if not found then
    insert into atum_private.agent_job_definitions(
      job_id,definition_revision,definition_digest,native_definition,atum_extension)
    values(v_job,r.revision,v_digest,v_native,v_extension);
  end if;
  insert into atum_private.agent_jobs(
    job_id,owner,assistant,agent,source_kind,source_id,definition_revision,definition_digest,
    enabled,source_schedule_kind,scheduled_next_run_at,manual_run_at,last_claimed_at,
    deleted_at,created_at,updated_at)
  values(v_job,r.owner,r.assistant,r.agent,'routine',r.id,r.revision,v_digest,
    r.enabled,r.schedule->>'kind',r.next_run_at,r.manual_run_at,r.last_claimed_at,
    null,r.created_at,clock_timestamp())
  on conflict(job_id) do update set owner=excluded.owner,assistant=excluded.assistant,
    agent=excluded.agent,definition_revision=excluded.definition_revision,
    definition_digest=excluded.definition_digest,enabled=excluded.enabled,
    source_schedule_kind=excluded.source_schedule_kind,
    scheduled_next_run_at=excluded.scheduled_next_run_at,manual_run_at=excluded.manual_run_at,
    last_claimed_at=excluded.last_claimed_at,deleted_at=null,updated_at=clock_timestamp()
  where atum_private.agent_jobs.source_kind='routine'
    and atum_private.agent_jobs.source_id=excluded.source_id
    and atum_private.agent_jobs.execution_generation=0
    and atum_private.agent_jobs.clock_state='projection_only';
  if not found then raise exception 'matrix_conflict' using errcode='PT409',detail='job_identity_conflict'; end if;
end $fn$;

create or replace function atum_private.agent_job_project_trigger()
returns trigger language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
begin
  if tg_op='DELETE' then
    update atum_private.agent_jobs set enabled=false,scheduled_next_run_at=null,manual_run_at=null,
      deleted_at=clock_timestamp(),updated_at=clock_timestamp()
      where source_kind='routine' and source_id=old.id and execution_generation=0
        and clock_state='projection_only';
    return old;
  end if;
  perform atum_private.agent_job_project(new);
  return new;
end $fn$;

drop function if exists atum_private.agent_job_managed_json(
  atum_private.agent_jobs,atum_private.agent_job_definitions);
drop function if exists atum_private.agent_job_arm_reconcile(text);
drop function if exists atum_private.agent_job_arm_json(atum_private.agent_job_arms);
drop table atum_private.agent_job_arms;

update atum_private.agent_jobs set execution_generation=0,clock_state='projection_only';
alter table atum_private.agent_jobs drop constraint agent_jobs_execution_generation_check;
alter table atum_private.agent_jobs drop constraint agent_jobs_clock_state_check;
alter table atum_private.agent_jobs add constraint agent_jobs_execution_generation_check
  check (execution_generation=0);
alter table atum_private.agent_jobs add constraint agent_jobs_clock_state_check
  check (clock_state='projection_only');

commit;
