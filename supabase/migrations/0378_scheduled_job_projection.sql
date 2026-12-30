-- 0378: project owner-visible routines into immutable Hermes v0.22.5 job definitions.
--
-- This is scheduling N3 only. The existing routine CRUD/revision/manual-run authority remains
-- the writer and the existing occurrence producer remains the only clock. Projected rows are
-- permanently `projection_only` at execution generation zero; no arm, claim or execution RPC is
-- added here. N4 consumes the authenticated current feed and exact historical revision resolver.
begin;
set local lock_timeout='10s';

do $guard$
begin
  if to_regclass('atum_private.agent_routines') is null
    or to_regclass('atum_private.agent_routine_seeds') is null
    or to_regclass('atum_private.agent_routine_import_items') is null
    or to_regprocedure('atum_private.agent_routine_schedule_id(uuid)') is null
    or to_regprocedure('atum_private.cloud_controller_assistant(uuid,uuid,text)') is null
  then raise exception '0378 refused: routine and controller authorities must be applied first'; end if;
  if to_regclass('atum_private.agent_jobs') is not null
    or to_regclass('atum_private.agent_job_definitions') is not null
  then raise exception '0378 refused: managed job projection already exists'; end if;
end $guard$;

create table atum_private.agent_jobs (
  job_id text primary key check (job_id ~ '^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$'),
  owner uuid not null references atum.principals(id) on delete restrict,
  assistant uuid not null references atum.assistants(id) on delete cascade,
  agent uuid not null references atum.principals(id) on delete cascade,
  source_kind text not null check (source_kind='routine'),
  source_id uuid not null,
  definition_revision bigint not null check (definition_revision between 1 and 9007199254740991),
  definition_digest text not null check (definition_digest ~ '^[a-f0-9]{64}$'),
  execution_generation bigint not null default 0 check (execution_generation=0),
  clock_state text not null default 'projection_only' check (clock_state='projection_only'),
  enabled boolean not null,
  source_schedule_kind text not null check (source_schedule_kind in ('once','daily','weekly','monthly')),
  scheduled_next_run_at timestamptz,
  manual_run_at timestamptz,
  last_claimed_at timestamptz,
  deleted_at timestamptz,
  created_at timestamptz not null,
  updated_at timestamptz not null default clock_timestamp(),
  unique(agent,source_kind,source_id),
  unique(job_id,definition_revision,definition_digest)
);
create index agent_jobs_agent_current on atum_private.agent_jobs(agent,job_id) where deleted_at is null;
alter table atum_private.agent_jobs enable row level security;
revoke all on atum_private.agent_jobs from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create table atum_private.agent_job_definitions (
  job_id text not null check (job_id ~ '^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$'),
  definition_revision bigint not null check (definition_revision between 1 and 9007199254740991),
  definition_digest text not null check (definition_digest ~ '^[a-f0-9]{64}$'),
  native_definition jsonb not null check (jsonb_typeof(native_definition)='object'
    and pg_column_size(native_definition)<=131072),
  atum_extension jsonb not null check (jsonb_typeof(atum_extension)='object'
    and pg_column_size(atum_extension)<=131072),
  created_at timestamptz not null default clock_timestamp(),
  primary key(job_id,definition_revision),
  unique(job_id,definition_revision,definition_digest)
);
alter table atum_private.agent_job_definitions enable row level security;
revoke all on atum_private.agent_job_definitions from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum_private.agent_job_native_schedule(p_schedule jsonb)
returns jsonb language plpgsql immutable set search_path=pg_catalog,pg_temp as $fn$
declare v_kind text:=p_schedule->>'kind'; v_hour integer; v_minute integer; v_day integer;
  v_expr text; v_display text; v_dow text;
begin
  if not atum_private.agent_routine_schedule_valid(p_schedule) then
    raise exception 'matrix_invalid' using errcode='22023',detail='invalid_schedule'; end if;
  if v_kind='once' then
    return jsonb_build_object('kind','once',
      'run_at',to_char((p_schedule->>'runAt')::timestamptz at time zone 'UTC',
        'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
      'display','once at '||(p_schedule->>'runAt'));
  end if;
  v_hour:=(p_schedule->>'hour')::integer; v_minute:=(p_schedule->>'minute')::integer;
  if v_kind='daily' then
    v_expr:=format('%s %s * * *',v_minute,v_hour);
    v_display:=format('daily at %s:%s',lpad(v_hour::text,2,'0'),lpad(v_minute::text,2,'0'));
  elsif v_kind='weekly' then
    select string_agg(case when value::integer=7 then '0' else value end,',' order by ordinality)
      into v_dow from jsonb_array_elements_text(p_schedule->'weekdays') with ordinality as d(value,ordinality);
    v_expr:=format('%s %s * * %s',v_minute,v_hour,v_dow);
    v_display:=format('weekly on %s at %s:%s',v_dow,lpad(v_hour::text,2,'0'),lpad(v_minute::text,2,'0'));
  else
    v_day:=(p_schedule->>'day')::integer;
    v_expr:=format('%s %s %s * *',v_minute,v_hour,v_day);
    v_display:=format('monthly on %s at %s:%s',v_day,lpad(v_hour::text,2,'0'),lpad(v_minute::text,2,'0'));
  end if;
  return jsonb_build_object('kind','cron','expr',v_expr,'display',v_display);
end $fn$;

create function atum_private.agent_job_native_definition(r atum_private.agent_routines)
returns jsonb language plpgsql stable set search_path=pg_catalog,pg_temp as $fn$
declare v_job text:=atum_private.agent_routine_schedule_id(r.id);
  v_schedule jsonb:=atum_private.agent_job_native_schedule(r.schedule);
begin
  return jsonb_build_object(
    'id',v_job,'name',r.title,'prompt',r.instruction,'skills','[]'::jsonb,'skill','null'::jsonb,
    'model','null'::jsonb,'provider','null'::jsonb,'base_url','null'::jsonb,
    'script','null'::jsonb,'no_agent',false,'monitor_script','null'::jsonb,
    'monitor_url','null'::jsonb,'context_from','null'::jsonb,'schedule',v_schedule,
    'schedule_display',v_schedule->>'display',
    'repeat',jsonb_build_object('times',case when r.schedule->>'kind'='once' then '1'::jsonb else 'null'::jsonb end,
      'completed',0),
    'deliver','origin','origin',jsonb_build_object('platform','atum','kind','managed_job','job_id',v_job),
    'enabled_toolsets','null'::jsonb,'workdir','null'::jsonb,'attach_to_session',false,
    'reasoning_effort','null'::jsonb,'failure_deliver','null'::jsonb,'interpreter','null'::jsonb);
end $fn$;

create function atum_private.agent_job_atum_extension(r atum_private.agent_routines)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $fn$
declare v_template text; v_home_job text; v_creator text:='user';
begin
  select s.seed_key into v_template from atum_private.agent_routine_seeds s
    where s.agent=r.agent and s.routine=r.id order by s.seed_key limit 1;
  if v_template is not null then v_creator:='system';
  else
    select i.home_job into v_home_job from atum_private.agent_routine_import_items i
      where i.agent=r.agent and i.routine=r.id and i.outcome='imported' order by i.created_at,i.home_job limit 1;
    if v_home_job is not null then v_creator:='import'; end if;
  end if;
  return jsonb_build_object(
    'profile','atum.managed-job-extension/1',
    'source',jsonb_build_object('kind','routine','routineId',r.id),
    'creator',jsonb_build_object('kind',v_creator,'templateKey',v_template,'originalHomeJobId',v_home_job),
    'routine',jsonb_build_object('schedule',r.schedule,'timezone',r.timezone,'notifications',r.notifications),
    'execution',jsonb_build_object('class','agent_turn','budgetClass','scheduled_occurrence',
      'audiencePolicyRef','agent-room/current','sourcePolicyRef','agent-runtime/current'));
end $fn$;

create function atum_private.agent_job_definition_digest(
  p_job text,p_revision bigint,p_native jsonb,p_extension jsonb)
returns text language sql stable set search_path=pg_catalog,pg_temp as $fn$
  select encode(extensions.digest(convert_to(jsonb_build_object(
    'jobId',p_job,'definitionRevision',p_revision,
    'nativeDefinition',p_native,'atumExtension',p_extension)::text,'utf8'),'sha256'),'hex')
$fn$;

create function atum_private.agent_job_project(r atum_private.agent_routines)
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
    -- Seed/import provenance is written immediately after the routine in the same
    -- transaction by the existing authorities. Enrich that initial `user`
    -- placeholder before any execution generation exists; every other same-revision
    -- mutation remains a conflict.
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

create function atum_private.agent_job_project_trigger()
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

create function atum_private.agent_job_provenance_trigger()
returns trigger language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare r atum_private.agent_routines;
begin
  if new.routine is null then return new; end if;
  select * into r from atum_private.agent_routines where id=new.routine;
  if found then perform atum_private.agent_job_project(r); end if;
  return new;
end $fn$;

create trigger agent_routine_job_projection
  after insert or update of title,instruction,schedule,timezone,enabled,notifications,revision,
    next_run_at,manual_run_at,last_claimed_at on atum_private.agent_routines
  for each row execute function atum_private.agent_job_project_trigger();
create trigger agent_routine_job_projection_delete
  after delete on atum_private.agent_routines
  for each row execute function atum_private.agent_job_project_trigger();
create trigger agent_routine_seed_job_provenance
  after insert or update of routine,seed_key on atum_private.agent_routine_seeds
  for each row execute function atum_private.agent_job_provenance_trigger();
create trigger agent_routine_import_job_provenance
  after insert or update of routine,outcome,home_job on atum_private.agent_routine_import_items
  for each row when (new.routine is not null)
  execute function atum_private.agent_job_provenance_trigger();

do $backfill$
declare r atum_private.agent_routines;
begin
  for r in select x.* from atum_private.agent_routines x order by x.created_at,x.id loop
    perform atum_private.agent_job_project(r);
  end loop;
end $backfill$;

create function atum_private.agent_job_definition_json(d atum_private.agent_job_definitions)
returns jsonb language sql stable security definer set search_path=pg_catalog,pg_temp as $fn$
  select jsonb_build_object('jobId',d.job_id,'definitionRevision',d.definition_revision,
    'definitionDigest',d.definition_digest,'nativeDefinition',d.native_definition,
    'atumExtension',d.atum_extension)
$fn$;

create function atum_private.agent_job_runtime_json(j atum_private.agent_jobs)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $fn$
declare v_scheduled bigint; v_manual bigint; v_next bigint; v_trigger text; v_state text;
begin
  v_scheduled:=case when j.enabled and j.scheduled_next_run_at is not null
    then floor(extract(epoch from j.scheduled_next_run_at)*1000) end;
  v_manual:=case when j.manual_run_at is not null
    then floor(extract(epoch from j.manual_run_at)*1000) end;
  if v_manual is not null and (v_scheduled is null or v_manual<=v_scheduled) then
    v_next:=v_manual; v_trigger:='manual';
  elsif v_scheduled is not null then v_next:=v_scheduled; v_trigger:='scheduled'; end if;
  v_state:=case when j.enabled then 'scheduled'
    when j.source_schedule_kind='once' and j.last_claimed_at is not null
      and j.scheduled_next_run_at is null and j.manual_run_at is null then 'completed'
    else 'paused' end;
  return jsonb_build_object('enabled',j.enabled,'state',v_state,
    'scheduledNextRunAt',v_scheduled,'manualRunAt',v_manual,
    'nextOccurrenceAt',v_next,'nextTrigger',v_trigger);
end $fn$;

create function atum.cloud_controller_agent_jobs(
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

create function atum.cloud_controller_agent_job_definition(
  p_controller uuid,p_executor uuid,p_credential_digest text,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare a atum.assistants; d atum_private.agent_job_definitions;
begin
  a:=atum_private.cloud_controller_assistant(p_controller,p_executor,p_credential_digest);
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or not atum_private.json_keys_exact(p_input,
      array['profile','jobId','definitionRevision','definitionDigest'])
    or p_input->>'profile'<>'atum.controller-job-resolve/1'
    or coalesce(p_input->>'jobId','') !~ '^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$'
    or jsonb_typeof(p_input->'definitionRevision')<>'number'
    or coalesce(p_input->>'definitionRevision','') !~ '^[1-9][0-9]{0,15}$'
    or (p_input->>'definitionRevision')::numeric>9007199254740991
    or coalesce(p_input->>'definitionDigest','') !~ '^[a-f0-9]{64}$'
  then raise exception 'matrix_invalid' using errcode='22023',detail='invalid'; end if;
  select definition.* into d from atum_private.agent_job_definitions definition
    join atum_private.agent_jobs job on job.job_id=definition.job_id
    where job.agent=a.principal and job.owner=a.owner_principal and job.assistant=a.id
      and definition.job_id=p_input->>'jobId'
      and definition.definition_revision=(p_input->>'definitionRevision')::bigint
      and definition.definition_digest=p_input->>'definitionDigest';
  if not found then raise exception 'matrix_not_found'; end if;
  return jsonb_build_object('profile','atum.controller-job-definition/1',
    'agentPrincipal',a.principal)||atum_private.agent_job_definition_json(d);
end $fn$;

revoke all on function
  atum_private.agent_job_native_schedule(jsonb),
  atum_private.agent_job_native_definition(atum_private.agent_routines),
  atum_private.agent_job_atum_extension(atum_private.agent_routines),
  atum_private.agent_job_definition_digest(text,bigint,jsonb,jsonb),
  atum_private.agent_job_project(atum_private.agent_routines),
  atum_private.agent_job_project_trigger(),
  atum_private.agent_job_provenance_trigger(),
  atum_private.agent_job_definition_json(atum_private.agent_job_definitions),
  atum_private.agent_job_runtime_json(atum_private.agent_jobs)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function
  atum.cloud_controller_agent_jobs(uuid,uuid,text),
  atum.cloud_controller_agent_job_definition(uuid,uuid,text,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function
  atum.cloud_controller_agent_jobs(uuid,uuid,text),
  atum.cloud_controller_agent_job_definition(uuid,uuid,text,jsonb)
  to service_role;

commit;
