-- 0380: durable external CronScheduler authority for managed Hermes jobs.
--
-- The platform persists one exact one-shot arm per current native job occurrence. A controller
-- claims an arm under its current executor lease, then uses the existing cloud occurrence
-- authority for uniqueness, catch-up admission and model-budget reservation. The arm remains
-- reclaimable until the controller durably confirms the occurrence was queued, so destroying a
-- sandbox or handing the lease to another controller cannot lose or duplicate the fire.
begin;
set local lock_timeout='10s';

do $guard$
begin
  if to_regclass('atum_private.agent_jobs') is null
    or to_regclass('atum_private.agent_job_definitions') is null
    or to_regprocedure('atum.cloud_controller_agent_jobs(uuid,uuid,text)') is null
    or to_regprocedure('atum.cloud_controller_occurrence(uuid,text,uuid,jsonb)') is null
  then raise exception '0380 refused: scheduling N3 and occurrence authority must be applied first'; end if;
  if to_regclass('atum_private.agent_job_arms') is not null
  then raise exception '0380 refused: durable job arms already exist'; end if;
end $guard$;

alter table atum_private.agent_jobs drop constraint agent_jobs_execution_generation_check;
alter table atum_private.agent_jobs drop constraint agent_jobs_clock_state_check;
alter table atum_private.agent_jobs add constraint agent_jobs_execution_generation_check
  check (execution_generation between 0 and 9007199254740991);
alter table atum_private.agent_jobs add constraint agent_jobs_clock_state_check
  check ((execution_generation=0 and clock_state='projection_only')
    or (execution_generation>0 and clock_state='external'));

create table atum_private.agent_job_arms (
  id uuid primary key default gen_random_uuid(),
  owner uuid not null references atum.principals(id) on delete restrict,
  assistant uuid not null references atum.assistants(id) on delete cascade,
  agent uuid not null references atum.principals(id) on delete cascade,
  job_id text not null,
  definition_revision bigint not null,
  definition_digest text not null,
  execution_generation bigint not null check (execution_generation between 1 and 9007199254740991),
  occurrence_at_ms bigint not null check (occurrence_at_ms between 0 and 9007199254740991),
  trigger_kind text not null check (trigger_kind in ('scheduled','manual')),
  catchup_window_ms integer not null check (catchup_window_ms between 120000 and 7200000),
  state text not null check (state in ('armed','claimed','fired','cancelled')),
  executor uuid references atum.matrix_executors(id) on delete set null,
  lease_token uuid,
  claim_expires_at timestamptz,
  occurrence uuid references atum_private.cloud_occurrences(id) on delete restrict,
  terminal_outcome text check (terminal_outcome in ('queued','missed','daily_cap','terminal')),
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  foreign key(job_id,definition_revision,definition_digest)
    references atum_private.agent_job_definitions(job_id,definition_revision,definition_digest) on delete restrict,
  unique(agent,job_id,definition_revision,definition_digest,execution_generation,occurrence_at_ms,trigger_kind),
  check ((state='armed' and executor is null and lease_token is null and claim_expires_at is null
      and occurrence is null and terminal_outcome is null)
    or (state='claimed' and executor is not null and lease_token is not null and claim_expires_at is not null
      and occurrence is null and terminal_outcome is null)
    or (state='fired' and executor is not null and lease_token is not null and claim_expires_at is not null
      and terminal_outcome is not null)
    or state='cancelled')
);
create unique index agent_job_arms_one_armed on atum_private.agent_job_arms(agent,job_id)
  where state='armed';
create index agent_job_arms_due on atum_private.agent_job_arms(occurrence_at_ms,agent)
  where state in ('armed','claimed');
alter table atum_private.agent_job_arms enable row level security;
revoke all on atum_private.agent_job_arms
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum_private.agent_job_arm_json(a atum_private.agent_job_arms)
returns jsonb language sql stable security definer set search_path=pg_catalog,pg_temp as $fn$
  select jsonb_build_object('armId',a.id,'executionGeneration',a.execution_generation,
    'occurrenceAt',a.occurrence_at_ms,'nextTrigger',a.trigger_kind,
    'catchupWindowMs',a.catchup_window_ms,'state',a.state,
    'claimExpiresAt',case when a.claim_expires_at is null then null
      else floor(extract(epoch from a.claim_expires_at)*1000) end)
$fn$;

create function atum_private.agent_job_arm_reconcile(p_job text)
returns void language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare j atum_private.agent_jobs; v_runtime jsonb; v_at bigint; v_trigger text; v_window integer;
begin
  select * into j from atum_private.agent_jobs where job_id=p_job for update;
  if not found then return; end if;
  v_runtime:=atum_private.agent_job_runtime_json(j);
  v_at:=case when v_runtime->'nextOccurrenceAt'='null'::jsonb then null
    else (v_runtime->>'nextOccurrenceAt')::bigint end;
  v_trigger:=v_runtime->>'nextTrigger';
  v_window:=case when j.source_schedule_kind='once' then 120000 else 7200000 end;

  update atum_private.agent_job_arms set state='cancelled',updated_at=clock_timestamp()
    where agent=j.agent and job_id=j.job_id and state='armed'
      and (j.execution_generation=0 or j.clock_state<>'external' or j.deleted_at is not null
        or not j.enabled or v_at is null
        or definition_revision<>j.definition_revision or definition_digest<>j.definition_digest
        or execution_generation<>j.execution_generation or occurrence_at_ms<>v_at
        or trigger_kind<>v_trigger);

  if j.execution_generation=0 or j.clock_state<>'external' or j.deleted_at is not null
    or not j.enabled or v_at is null then return; end if;
  if exists(select 1 from atum_private.agent_job_arms a where a.agent=j.agent and a.job_id=j.job_id
      and a.definition_revision=j.definition_revision and a.definition_digest=j.definition_digest
      and a.execution_generation=j.execution_generation and a.occurrence_at_ms=v_at
      and a.trigger_kind=v_trigger and a.state in ('armed','claimed')) then return; end if;
  insert into atum_private.agent_job_arms(owner,assistant,agent,job_id,definition_revision,
    definition_digest,execution_generation,occurrence_at_ms,trigger_kind,catchup_window_ms,state)
  values(j.owner,j.assistant,j.agent,j.job_id,j.definition_revision,j.definition_digest,
    j.execution_generation,v_at,v_trigger,v_window,'armed');
end $fn$;

-- N3's projection writer was intentionally generation-zero-only. Once a canary is activated, keep
-- projecting owner edits into the same managed job and atomically reconcile its external arm.
create or replace function atum_private.agent_job_project(r atum_private.agent_routines)
returns void language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare v_job text:=atum_private.agent_routine_schedule_id(r.id); v_native jsonb;
  v_extension jsonb; v_digest text; v_prior atum_private.agent_job_definitions;
  v_generation bigint:=0; v_clock text:='projection_only';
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
  select coalesce(max(execution_generation),0) into v_generation from atum_private.agent_jobs
    where agent=r.agent and execution_generation>0 and clock_state='external';
  if v_generation>0 then v_clock:='external'; end if;
  insert into atum_private.agent_jobs(
    job_id,owner,assistant,agent,source_kind,source_id,definition_revision,definition_digest,
    execution_generation,clock_state,enabled,source_schedule_kind,scheduled_next_run_at,manual_run_at,last_claimed_at,
    deleted_at,created_at,updated_at)
  values(v_job,r.owner,r.assistant,r.agent,'routine',r.id,r.revision,v_digest,
    v_generation,v_clock,r.enabled,r.schedule->>'kind',r.next_run_at,r.manual_run_at,r.last_claimed_at,
    null,r.created_at,clock_timestamp())
  on conflict(job_id) do update set owner=excluded.owner,assistant=excluded.assistant,
    agent=excluded.agent,definition_revision=excluded.definition_revision,
    definition_digest=excluded.definition_digest,enabled=excluded.enabled,
    source_schedule_kind=excluded.source_schedule_kind,
    scheduled_next_run_at=excluded.scheduled_next_run_at,manual_run_at=excluded.manual_run_at,
    last_claimed_at=excluded.last_claimed_at,deleted_at=null,updated_at=clock_timestamp()
  where atum_private.agent_jobs.source_kind='routine'
    and atum_private.agent_jobs.source_id=excluded.source_id;
  if not found then raise exception 'matrix_conflict' using errcode='PT409',detail='job_identity_conflict'; end if;
  perform atum_private.agent_job_arm_reconcile(v_job);
end $fn$;

create or replace function atum_private.agent_job_project_trigger()
returns trigger language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare v_job text;
begin
  if tg_op='DELETE' then
    v_job:=atum_private.agent_routine_schedule_id(old.id);
    update atum_private.agent_jobs set enabled=false,scheduled_next_run_at=null,manual_run_at=null,
      deleted_at=clock_timestamp(),updated_at=clock_timestamp()
      where source_kind='routine' and source_id=old.id;
    perform atum_private.agent_job_arm_reconcile(v_job);
    return old;
  end if;
  perform atum_private.agent_job_project(new);
  return new;
end $fn$;

-- The legacy occurrence adapter bound routine claims to agent_routine_digest. Managed native
-- occurrences intentionally carry the immutable native-definition digest instead; accept that
-- digest only after the job has entered the nonzero external generation.
create or replace function atum_private.agent_routine_after_claim(p_input jsonb,p_result jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare routine_id uuid; occurrence atum_private.cloud_occurrences; r atum_private.agent_routines;
  j atum_private.agent_jobs; at_ms bigint; manual_ms bigint; scheduled_ms bigint; claimed_ms bigint;
  next_at timestamptz; v_digest text;
begin
  if p_input->>'operation'<>'claim' or coalesce(p_input->>'scheduleId','') !~ '^ar_[0-9a-f]{32}$'
    or coalesce(p_result->>'occurrenceId','') !~ '^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$'
  then return p_result; end if;
  routine_id:=substring(p_input->>'scheduleId' from 4)::uuid;
  at_ms:=(p_input->>'occurrenceAt')::bigint;
  select * into occurrence from atum_private.cloud_occurrences
    where id=(p_result->>'occurrenceId')::uuid for update;
  if not found then return p_result; end if;
  select * into r from atum_private.agent_routines where id=routine_id and agent=occurrence.agent for update;
  if not found then
    if occurrence.state='claimed' then
      update atum_private.cloud_occurrences set state='skipped',skip_reason='revoked',lease_token=null,
        updated_at=clock_timestamp() where id=occurrence.id returning * into occurrence;
      return atum_private.cloud_occurrence_json(occurrence);
    end if;
    return p_result;
  end if;
  select * into j from atum_private.agent_jobs where job_id=p_input->>'scheduleId'
    and agent=occurrence.agent and execution_generation>0 and clock_state='external';
  v_digest:=case when found then j.definition_digest else atum_private.agent_routine_digest(r) end;
  manual_ms:=case when r.manual_run_at is null then null else floor(extract(epoch from r.manual_run_at)*1000) end;
  scheduled_ms:=case when r.next_run_at is null then null else floor(extract(epoch from r.next_run_at)*1000) end;
  claimed_ms:=case when r.last_claimed_at is null then null else floor(extract(epoch from r.last_claimed_at)*1000) end;
  if v_digest<>p_input->>'definitionDigest' then
    if occurrence.state='claimed' then
      update atum_private.cloud_occurrences set state='skipped',skip_reason='revoked',lease_token=null,
        updated_at=clock_timestamp() where id=occurrence.id returning * into occurrence;
      return atum_private.cloud_occurrence_json(occurrence);
    end if;
    return p_result;
  end if;
  if claimed_ms is not distinct from at_ms then return p_result; end if;
  if at_ms is distinct from manual_ms and (not r.enabled or at_ms is distinct from scheduled_ms) then
    if occurrence.state='claimed' then
      update atum_private.cloud_occurrences set state='skipped',skip_reason='revoked',lease_token=null,
        updated_at=clock_timestamp() where id=occurrence.id returning * into occurrence;
      return atum_private.cloud_occurrence_json(occurrence);
    end if;
    return p_result;
  end if;
  if at_ms is not distinct from manual_ms then r.manual_run_at:=null; end if;
  if r.enabled and at_ms is not distinct from scheduled_ms then
    if r.schedule->>'kind'='once' then r.enabled:=false; r.next_run_at:=null;
    else r.next_run_at:=atum_private.agent_routine_next_at(r.schedule,r.timezone,
      to_timestamp(at_ms/1000.0)+interval '1 millisecond'); end if;
  end if;
  update atum_private.agent_routines set enabled=r.enabled,next_run_at=r.next_run_at,
    manual_run_at=r.manual_run_at,last_claimed_at=to_timestamp(at_ms/1000.0),updated_at=clock_timestamp()
    where id=r.id;
  return p_result;
end $fn$;

create or replace function atum_private.agent_routine_before_occurrence(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare result jsonb; o atum_private.cloud_occurrences; f atum_private.first_run_google;
  j atum_private.agent_jobs;
begin
  if p_input->>'operation'='dispatch'
    and coalesce(p_input->>'occurrenceId','') ~ '^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$' then
    select * into o from atum_private.cloud_occurrences where id=(p_input->>'occurrenceId')::uuid;
    if found then select * into j from atum_private.agent_jobs where job_id=o.schedule_id and agent=o.agent
      and execution_generation>0 and clock_state='external'; end if;
    if j.job_id is not null then
      if o.definition_digest<>j.definition_digest then
        if o.state='claimed' then update atum_private.cloud_occurrences
          set state='skipped',skip_reason='revoked',lease_token=null,updated_at=clock_timestamp()
          where id=o.id returning * into o; end if;
        return atum_private.cloud_occurrence_json(o);
      end if;
      select * into f from atum_private.first_run_google where routine is not null
        and atum_private.agent_routine_schedule_id(routine)=o.schedule_id and owner=o.owner;
      if f.owner is not null and o.state='claimed' and (f.state<>'admitted'
        or not exists(select 1 from atum.assistants where id=f.assistant and is_default and status='active' and principal=o.agent)
        or not exists(select 1 from atum_private.google_connections where owner=f.owner and revision=f.google_revision and state='ready')) then
        update atum_private.cloud_occurrences set state='skipped',skip_reason='revoked',lease_token=null,
          updated_at=clock_timestamp() where id=o.id returning * into o;
        return atum_private.cloud_occurrence_json(o);
      end if;
      return null;
    end if;
  end if;
  result:=atum_private.agent_routine_before_occurrence_pre_0263(
    p_controller,p_credential_digest,p_executor,p_input);
  if result is not null or p_input->>'operation'<>'dispatch' then return result; end if;
  select * into o from atum_private.cloud_occurrences where id=(p_input->>'occurrenceId')::uuid;
  select * into f from atum_private.first_run_google where routine is not null
    and atum_private.agent_routine_schedule_id(routine)=o.schedule_id and owner=o.owner;
  if f.owner is not null and o.state='claimed' and (f.state<>'admitted'
    or not exists(select 1 from atum.assistants where id=f.assistant and is_default and status='active' and principal=o.agent)
    or not exists(select 1 from atum_private.google_connections where owner=f.owner and revision=f.google_revision and state='ready')) then
    update atum_private.cloud_occurrences set state='skipped',skip_reason='revoked',lease_token=null,
      updated_at=clock_timestamp() where id=o.id returning * into o;
    return atum_private.cloud_occurrence_json(o);
  end if;
  return null;
end $fn$;

create function atum_private.agent_job_managed_json(
  j atum_private.agent_jobs,d atum_private.agent_job_definitions)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $fn$
declare v_arm atum_private.agent_job_arms; v_runtime jsonb:=atum_private.agent_job_runtime_json(j);
begin
  select * into v_arm from atum_private.agent_job_arms a
    where a.agent=j.agent and a.job_id=j.job_id and a.execution_generation=j.execution_generation
      and a.definition_revision=j.definition_revision and a.definition_digest=j.definition_digest
      and a.state in ('armed','claimed')
      and a.occurrence_at_ms=(v_runtime->>'nextOccurrenceAt')::bigint
    order by case a.state when 'armed' then 0 else 1 end,a.created_at limit 1;
  return atum_private.agent_job_definition_json(d)||jsonb_build_object(
    'executionGeneration',j.execution_generation,'clockState','external',
    'runtime',v_runtime,'arm',case when v_arm.id is null then 'null'::jsonb
      else atum_private.agent_job_arm_json(v_arm) end);
exception when invalid_text_representation then
  return atum_private.agent_job_definition_json(d)||jsonb_build_object(
    'executionGeneration',j.execution_generation,'clockState','external',
    'runtime',v_runtime,'arm','null'::jsonb);
end $fn$;

create or replace function atum.cloud_controller_agent_jobs(
  p_controller uuid,p_executor uuid,p_credential_digest text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare a atum.assistants; v_jobs jsonb; v_external boolean;
begin
  a:=atum_private.cloud_controller_assistant(p_controller,p_executor,p_credential_digest);
  select coalesce(bool_or(j.execution_generation>0),false) into v_external
    from atum_private.agent_jobs j where j.agent=a.principal and j.owner=a.owner_principal
      and j.assistant=a.id and j.deleted_at is null;
  if v_external then
    select coalesce(jsonb_agg(atum_private.agent_job_managed_json(j,d) order by j.job_id),'[]'::jsonb)
      into v_jobs from atum_private.agent_jobs j join atum_private.agent_job_definitions d
        on d.job_id=j.job_id and d.definition_revision=j.definition_revision
          and d.definition_digest=j.definition_digest
      where j.agent=a.principal and j.owner=a.owner_principal and j.assistant=a.id
        and j.deleted_at is null and j.execution_generation>0 and j.clock_state='external';
  else
    select coalesce(jsonb_agg(atum_private.agent_job_definition_json(d)||jsonb_build_object(
        'executionGeneration',j.execution_generation,'clockState',j.clock_state,
        'runtime',atum_private.agent_job_runtime_json(j)) order by j.job_id),'[]'::jsonb)
      into v_jobs from atum_private.agent_jobs j join atum_private.agent_job_definitions d
        on d.job_id=j.job_id and d.definition_revision=j.definition_revision
          and d.definition_digest=j.definition_digest
      where j.agent=a.principal and j.owner=a.owner_principal and j.assistant=a.id
        and j.deleted_at is null;
  end if;
  return jsonb_build_object('profile',case when v_external then 'atum.controller-jobs/2'
      else 'atum.controller-jobs/1' end,'agentPrincipal',a.principal,
    'legacyState',atum_private.agent_routine_legacy_state(a.principal),'jobs',v_jobs);
end $fn$;

create function atum.cloud_controller_agent_job_reconcile(
  p_controller uuid,p_executor uuid,p_credential_digest text,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare a atum.assistants; l atum_private.matrix_executor_leases; j atum_private.agent_jobs;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or not atum_private.json_keys_exact(p_input,array['profile','operation','leaseToken'])
    or p_input->>'profile'<>'atum.controller-job-reconcile/1'
    or p_input->>'operation'<>'reconcile' or not atum_private.json_uuid(p_input->'leaseToken')
  then raise exception 'matrix_invalid' using errcode='22023',detail='invalid'; end if;
  a:=atum_private.cloud_controller_assistant(p_controller,p_executor,p_credential_digest);
  select * into l from atum_private.matrix_executor_leases where agent=a.principal
    and executor=p_executor and token=(p_input->>'leaseToken')::uuid
    and expires_at>clock_timestamp() for share;
  if not found then raise exception 'matrix_denied' using detail='stale_term'; end if;
  if atum_private.agent_routine_legacy_state(a.principal)<>'clear'
  then raise exception 'matrix_denied' using detail='legacy_present'; end if;
  update atum_private.agent_jobs set execution_generation=greatest(execution_generation,1),
    clock_state='external',updated_at=clock_timestamp()
    where agent=a.principal and deleted_at is null;
  for j in select x.* from atum_private.agent_jobs x where x.agent=a.principal
      and x.deleted_at is null for update loop
    perform atum_private.agent_job_arm_reconcile(j.job_id);
  end loop;
  return atum.cloud_controller_agent_jobs(p_controller,p_executor,p_credential_digest);
end $fn$;

create function atum.cloud_controller_agent_job_fire(
  p_controller uuid,p_executor uuid,p_credential_digest text,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare a atum.assistants; l atum_private.matrix_executor_leases; arm atum_private.agent_job_arms;
  d atum_private.agent_job_definitions; o atum_private.cloud_occurrences; v_op text:=p_input->>'operation';
  v_occurrence uuid; v_outcome text;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or v_op not in ('claim','complete')
    or p_input->>'profile'<>'atum.controller-job-fire/1'
    or not atum_private.json_uuid(p_input->'leaseToken')
    or (v_op='claim' and not atum_private.json_keys_exact(p_input,array['profile','operation','leaseToken']))
    or (v_op='complete' and (not atum_private.json_keys_exact(p_input,
        array['profile','operation','leaseToken','armId','occurrenceId','outcome'])
      or not atum_private.json_uuid(p_input->'armId')
      or (p_input->'occurrenceId'<>'null'::jsonb and not atum_private.json_uuid(p_input->'occurrenceId'))
      or p_input->>'outcome' not in ('queued','missed','daily_cap','terminal')))
  then raise exception 'matrix_invalid' using errcode='22023',detail='invalid'; end if;
  a:=atum_private.cloud_controller_assistant(p_controller,p_executor,p_credential_digest);
  select * into l from atum_private.matrix_executor_leases where agent=a.principal
    and executor=p_executor and token=(p_input->>'leaseToken')::uuid
    and expires_at>clock_timestamp() for share;
  if not found then raise exception 'matrix_denied' using detail='stale_term'; end if;

  if v_op='claim' then
    select candidate.* into arm from atum_private.agent_job_arms candidate
      join atum_private.agent_jobs j on j.job_id=candidate.job_id and j.agent=candidate.agent
        and j.execution_generation=candidate.execution_generation and j.clock_state='external'
      where candidate.agent=a.principal and candidate.occurrence_at_ms<=floor(extract(epoch from clock_timestamp())*1000)
        and (candidate.state='armed' or candidate.state='claimed'
          and (candidate.lease_token=(p_input->>'leaseToken')::uuid
            or candidate.claim_expires_at<=clock_timestamp()))
      order by candidate.occurrence_at_ms,candidate.created_at
      for update of candidate skip locked limit 1;
    if not found then return jsonb_build_object('profile','atum.controller-job-fire/1',
      'operation','claimed','agentPrincipal',a.principal,'fire','null'::jsonb); end if;
    update atum_private.agent_job_arms set state='claimed',executor=p_executor,
      lease_token=(p_input->>'leaseToken')::uuid,
      claim_expires_at=least(l.expires_at,clock_timestamp()+interval '120 seconds'),
      updated_at=clock_timestamp() where id=arm.id returning * into arm;
    select * into d from atum_private.agent_job_definitions where job_id=arm.job_id
      and definition_revision=arm.definition_revision and definition_digest=arm.definition_digest;
    return jsonb_build_object('profile','atum.controller-job-fire/1','operation','claimed',
      'agentPrincipal',a.principal,'fire',atum_private.agent_job_definition_json(d)
        ||jsonb_build_object('arm',atum_private.agent_job_arm_json(arm)));
  end if;

  v_occurrence:=case when p_input->'occurrenceId'='null'::jsonb then null
    else (p_input->>'occurrenceId')::uuid end;
  v_outcome:=p_input->>'outcome';
  select * into arm from atum_private.agent_job_arms where id=(p_input->>'armId')::uuid
    and agent=a.principal for update;
  if not found then raise exception 'matrix_not_found'; end if;
  if arm.state='fired' and arm.occurrence is not distinct from v_occurrence
    and arm.terminal_outcome=v_outcome then
    return jsonb_build_object('profile','atum.controller-job-fire/1','operation','completed',
      'agentPrincipal',a.principal,'armId',arm.id,'occurrenceId',arm.occurrence,
      'outcome',arm.terminal_outcome);
  end if;
  if arm.state<>'claimed' or arm.executor<>p_executor
    or arm.lease_token<>(p_input->>'leaseToken')::uuid
  then raise exception 'matrix_denied' using detail='wrong_state'; end if;
  if v_occurrence is null then
    if v_outcome<>'daily_cap' then raise exception 'matrix_invalid' using detail='occurrence_required'; end if;
  else
    select * into o from atum_private.cloud_occurrences where id=v_occurrence and agent=arm.agent
      and schedule_id=arm.job_id and occurrence_at_ms=arm.occurrence_at_ms
      and definition_digest=arm.definition_digest;
    if not found then raise exception 'matrix_conflict' using errcode='PT409',detail='occurrence_mismatch'; end if;
  end if;
  update atum_private.agent_job_arms set state='fired',occurrence=v_occurrence,
    terminal_outcome=v_outcome,updated_at=clock_timestamp() where id=arm.id returning * into arm;
  return jsonb_build_object('profile','atum.controller-job-fire/1','operation','completed',
    'agentPrincipal',a.principal,'armId',arm.id,'occurrenceId',arm.occurrence,
    'outcome',arm.terminal_outcome);
end $fn$;

-- Cut over the legacy producer feed at the same durable generation boundary. An old/N4-only
-- controller then fails closed (no due rows) instead of racing the external arm ledger.
alter function atum.cloud_controller_agent_routines(uuid,uuid,text) set schema atum_private;
alter function atum_private.cloud_controller_agent_routines(uuid,uuid,text)
  rename to cloud_controller_agent_routines_pre_0380;
create function atum.cloud_controller_agent_routines(
  p_controller uuid,p_executor uuid,p_credential_digest text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare v_result jsonb; a atum.assistants;
begin
  v_result:=atum_private.cloud_controller_agent_routines_pre_0380(
    p_controller,p_executor,p_credential_digest);
  a:=atum_private.cloud_controller_assistant(p_controller,p_executor,p_credential_digest);
  if exists(select 1 from atum_private.agent_jobs where agent=a.principal
      and execution_generation>0 and clock_state='external') then
    return jsonb_set(v_result,'{routines}','[]'::jsonb);
  end if;
  return v_result;
end $fn$;

revoke all on function
  atum_private.agent_job_arm_json(atum_private.agent_job_arms),
  atum_private.agent_job_arm_reconcile(text),
  atum_private.agent_job_managed_json(atum_private.agent_jobs,atum_private.agent_job_definitions),
  atum_private.cloud_controller_agent_routines_pre_0380(uuid,uuid,text),
  atum.cloud_controller_agent_routines(uuid,uuid,text),
  atum.cloud_controller_agent_job_reconcile(uuid,uuid,text,jsonb),
  atum.cloud_controller_agent_job_fire(uuid,uuid,text,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function
  atum.cloud_controller_agent_routines(uuid,uuid,text),
  atum.cloud_controller_agent_job_reconcile(uuid,uuid,text,jsonb),
  atum.cloud_controller_agent_job_fire(uuid,uuid,text,jsonb)
  to service_role;

commit;
