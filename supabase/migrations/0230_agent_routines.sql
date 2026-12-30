-- Owner-managed phone routines, executed by the existing cloud occurrence path.
-- The platform owns definitions/CAS; the controller remains the sole scheduler
-- and Hermes remains the turn executor. No cron string crosses the native API.
begin;

do $$ begin
  if to_regprocedure('atum.cloud_controller_occurrence(uuid,text,uuid,jsonb)') is null
    or md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum.cloud_controller_occurrence(uuid,text,uuid,jsonb)'))) <> '66009cbbc47988eac3caf4dfc3993681'
  then raise exception '0230 apply refused: occurrence authority changed after review'; end if;
end $$;

create function atum_private.agent_routine_exact(p_value jsonb,p_keys text[])
returns boolean language sql immutable set search_path=pg_catalog,pg_temp as $$
  select p_value is not null and jsonb_typeof(p_value)='object'
    and (select array_agg(k order by k) from jsonb_object_keys(p_value) k)
      is not distinct from (select array_agg(k order by k) from unnest(p_keys) k);
$$;

create function atum_private.agent_routine_schedule_valid(p_schedule jsonb)
returns boolean language plpgsql stable set search_path=pg_catalog,pg_temp as $$
declare kind text; item jsonb; seen integer[]:='{}'; value integer;
begin
  if p_schedule is null or jsonb_typeof(p_schedule)<>'object'
    or jsonb_typeof(p_schedule->'kind')<>'string' then return false; end if;
  kind:=p_schedule->>'kind';
  if kind='once' then
    if not atum_private.agent_routine_exact(p_schedule,array['kind','runAt'])
      or jsonb_typeof(p_schedule->'runAt')<>'string'
      or length(p_schedule->>'runAt')>40
      or (p_schedule->>'runAt') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}([.][0-9]{1,6})?(Z|[+-][0-9]{2}(:[0-9]{2})?)$'
      then return false; end if;
    perform (p_schedule->>'runAt')::timestamptz;
    return true;
  end if;
  if kind='daily' then
    if not atum_private.agent_routine_exact(p_schedule,array['kind','hour','minute']) then return false; end if;
  elsif kind='weekly' then
    if not atum_private.agent_routine_exact(p_schedule,array['kind','hour','minute','weekdays'])
      or jsonb_typeof(p_schedule->'weekdays')<>'array'
      or jsonb_array_length(p_schedule->'weekdays') not between 1 and 7 then return false; end if;
    for item in select * from jsonb_array_elements(p_schedule->'weekdays') loop
      if jsonb_typeof(item)<>'number' or item::text !~ '^[1-7]$' then return false; end if;
      value:=(item#>>'{}')::integer;
      if value=any(seen) then return false; end if;
      seen:=array_append(seen,value);
    end loop;
  elsif kind='monthly' then
    if not atum_private.agent_routine_exact(p_schedule,array['kind','day','hour','minute'])
      or jsonb_typeof(p_schedule->'day')<>'number'
      or (p_schedule->>'day') !~ '^(?:[1-9]|1[0-9]|2[0-8])$' then return false; end if;
  else return false;
  end if;
  return jsonb_typeof(p_schedule->'hour')='number'
    and (p_schedule->>'hour') ~ '^(?:[0-9]|1[0-9]|2[0-3])$'
    and jsonb_typeof(p_schedule->'minute')='number'
    and (p_schedule->>'minute') ~ '^(?:[0-9]|[1-5][0-9])$';
exception when others then return false;
end $$;

create function atum_private.agent_routine_schedule_id(p_routine uuid)
returns text language sql immutable set search_path=pg_catalog,pg_temp as $$
  select 'ar_'||replace(p_routine::text,'-','');
$$;

create function atum_private.agent_routine_next_at(
  p_schedule jsonb,p_timezone text,p_after timestamptz)
returns timestamptz language plpgsql stable set search_path=pg_catalog,pg_temp as $$
declare kind text:=p_schedule->>'kind'; local_after timestamp; local_candidate timestamp;
  candidate timestamptz; day_offset integer; hour integer; minute integer;
begin
  if not atum_private.agent_routine_schedule_valid(p_schedule)
    or not exists(select 1 from pg_timezone_names where name=p_timezone) then return null; end if;
  if kind='once' then
    candidate:=(p_schedule->>'runAt')::timestamptz;
    return case when candidate>=p_after-interval '120 seconds' then candidate end;
  end if;
  hour:=(p_schedule->>'hour')::integer; minute:=(p_schedule->>'minute')::integer;
  local_after:=p_after at time zone p_timezone;
  for day_offset in 0..62 loop
    local_candidate:=date_trunc('day',local_after)+make_interval(days=>day_offset,hours=>hour,mins=>minute);
    candidate:=local_candidate at time zone p_timezone;
    if candidate<=p_after then continue; end if;
    if kind='daily'
      or kind='weekly' and p_schedule->'weekdays' @> to_jsonb(array[extract(isodow from local_candidate)::integer])
      or kind='monthly' and extract(day from local_candidate)::integer=(p_schedule->>'day')::integer
    then return candidate; end if;
  end loop;
  return null;
end $$;

create table atum_private.agent_routines (
  id uuid primary key default gen_random_uuid(),
  owner uuid not null references atum.principals(id) on delete restrict,
  assistant uuid not null references atum.assistants(id) on delete cascade,
  agent uuid not null references atum.principals(id) on delete restrict,
  title text not null check (title=btrim(title) and char_length(title) between 1 and 120
    and title !~ '[\x00-\x1F\x7F]'),
  instruction text not null check (instruction=btrim(instruction) and char_length(instruction) between 1 and 20000
    and octet_length(instruction)<=65536 and instruction !~ '[\x00\x0B\x0C\x7F]'),
  schedule jsonb not null check (atum_private.agent_routine_schedule_valid(schedule)),
  timezone text not null check (length(timezone) between 1 and 64),
  enabled boolean not null,
  notifications boolean not null,
  revision bigint not null default 1 check (revision>=1),
  next_run_at timestamptz,
  manual_run_at timestamptz,
  last_claimed_at timestamptz,
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  unique(owner,id),
  unique(agent,id)
);
create index agent_routines_agent_next on atum_private.agent_routines(agent,next_run_at)
  where enabled or manual_run_at is not null;
alter table atum_private.agent_routines enable row level security;
revoke all on atum_private.agent_routines from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create table atum_private.agent_routine_requests (
  owner uuid not null references atum.principals(id) on delete restrict,
  request uuid not null,
  assistant uuid not null,
  routine uuid,
  fingerprint text not null check (fingerprint ~ '^[a-f0-9]{64}$'),
  result jsonb not null,
  created_at timestamptz not null default clock_timestamp(),
  primary key(owner,request)
);
alter table atum_private.agent_routine_requests enable row level security;
revoke all on atum_private.agent_routine_requests from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- The controller reports the current home generation's legacy schedule
-- inventory. Platform routines are enabled only after a real empty inventory;
-- unknown/present keeps the old scheduler authoritative.
create table atum_private.agent_routine_inventory (
  agent uuid primary key references atum.principals(id) on delete cascade,
  owner uuid not null references atum.principals(id) on delete restrict,
  assistant uuid not null unique references atum.assistants(id) on delete cascade,
  home_generation bigint not null check (home_generation>=0),
  schedule_count integer not null check (schedule_count between 0 and 64),
  schedules_digest text not null check (schedules_digest ~ '^[a-f0-9]{64}$'),
  observed_at timestamptz not null default clock_timestamp()
);
alter table atum_private.agent_routine_inventory enable row level security;
revoke all on atum_private.agent_routine_inventory from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum_private.agent_routine_legacy_state(p_agent uuid)
returns text language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select case when i.agent is null then 'unknown'
    when i.schedule_count=0 then 'clear' else 'present' end
  from (select p_agent agent) seed left join atum_private.agent_routine_inventory i using(agent);
$$;

create function atum_private.agent_routine_effective_at(r atum_private.agent_routines)
returns timestamptz language sql immutable set search_path=pg_catalog,pg_temp as $$
  select case
    when r.manual_run_at is not null and r.enabled and r.next_run_at is not null
      then least(r.manual_run_at,r.next_run_at)
    when r.manual_run_at is not null then r.manual_run_at
    when r.enabled then r.next_run_at
    else null
  end;
$$;

create function atum_private.agent_routine_digest(r atum_private.agent_routines)
returns text language sql stable set search_path=pg_catalog,pg_temp as $$
  select encode(extensions.digest(convert_to(jsonb_build_object(
    'id',r.id,'title',r.title,'instruction',r.instruction,'schedule',r.schedule,
    'timezone',r.timezone,'notifications',r.notifications,'revision',r.revision
  )::text,'utf8'),'sha256'),'hex');
$$;

create function atum_private.agent_routine_json(r atum_private.agent_routines)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare o atum_private.cloud_occurrences; effective timestamptz:=atum_private.agent_routine_effective_at(r);
begin
  select * into o from atum_private.cloud_occurrences
    where agent=r.agent and schedule_id=atum_private.agent_routine_schedule_id(r.id)
    order by occurrence_at_ms desc limit 1;
  return jsonb_build_object(
    'id',r.id,'title',r.title,'instruction',r.instruction,'schedule',r.schedule,
    'timezone',r.timezone,'enabled',r.enabled,'notifications',r.notifications,
    'revision',r.revision,
    'nextRunAt',case when effective is null then null else floor(extract(epoch from effective)*1000) end,
    'lastRun',case when o.id is null then null else jsonb_strip_nulls(jsonb_build_object(
      'occurrenceId',o.id,'scheduledAt',o.occurrence_at_ms,'state',o.state,
      'outcome',o.outcome,'skipReason',o.skip_reason)) end
  );
end $$;

create function atum.matrix_agent_routines(p_owner uuid,p_assistant uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants; routines jsonb;
begin
  a:=atum_private.matrix_owned_assistant(p_owner,p_assistant);
  select coalesce(jsonb_agg(atum_private.agent_routine_json(r) order by r.created_at,r.id),'[]'::jsonb)
    into routines from atum_private.agent_routines r where r.owner=p_owner and r.assistant=a.id;
  return jsonb_build_object('profile','atum.agent-routines/1','assistantId',a.id,
    'assistantPrincipal',a.principal,'serverTime',floor(extract(epoch from clock_timestamp())*1000),
    'legacyState',atum_private.agent_routine_legacy_state(a.principal),
    'routines',routines);
end $$;

create function atum_private.agent_routine_input(
  p_title text,p_instruction text,p_schedule jsonb,p_timezone text)
returns boolean language sql stable set search_path=pg_catalog,pg_temp as $$
  select p_title is not null and p_title=btrim(p_title) and char_length(p_title) between 1 and 120
    and p_title !~ '[\x00-\x1F\x7F]'
    and p_instruction is not null and p_instruction=btrim(p_instruction)
    and char_length(p_instruction) between 1 and 20000 and octet_length(p_instruction)<=65536
    and p_instruction !~ '[\x00\x0B\x0C\x7F]'
    and atum_private.agent_routine_schedule_valid(p_schedule)
    and p_timezone is not null and length(p_timezone) between 1 and 64
    and exists(select 1 from pg_timezone_names where name=p_timezone);
$$;

create function atum.matrix_agent_routine_mutate(
  p_owner uuid,p_assistant uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants; op text:=p_input->>'operation'; request_id uuid; routine_id uuid;
  prior atum_private.agent_routine_requests; r atum_private.agent_routines;
  fingerprint text; result jsonb; expected bigint; v_next timestamptz;
  v_title text; v_instruction text; v_schedule jsonb; v_timezone text; v_enabled boolean; v_notifications boolean;
begin
  a:=atum_private.matrix_owned_assistant(p_owner,p_assistant);
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or coalesce(p_input->>'requestId','') !~ '^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$'
    or op not in ('create','update','delete','run') then raise exception 'matrix_invalid'; end if;
  request_id:=(p_input->>'requestId')::uuid;
  fingerprint:=encode(extensions.digest(convert_to(p_input::text,'utf8'),'sha256'),'hex');
  -- A retry that reaches two workers at once still performs one mutation.  The
  -- request row cannot be used as the mutex while it does not exist yet.
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.agent-routine-request:'||p_owner::text||':'||request_id::text,228));
  select * into prior from atum_private.agent_routine_requests
    where owner=p_owner and request=request_id for update;
  if found then
    if prior.assistant<>a.id or prior.fingerprint<>fingerprint then
      raise exception 'matrix_conflict' using errcode='PT409';
    end if;
    return prior.result;
  end if;

  if op='create' then
    if not atum_private.agent_routine_exact(p_input,array['operation','requestId','title','instruction',
      'schedule','timezone','enabled','notifications']) then raise exception 'matrix_invalid'; end if;
  else
    if not atum_private.agent_routine_exact(p_input,case when op='update' then
      array['operation','requestId','routineId','expectedRevision','title','instruction','schedule','timezone','enabled','notifications']
      else array['operation','requestId','routineId','expectedRevision'] end)
      or coalesce(p_input->>'routineId','') !~ '^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$'
      or jsonb_typeof(p_input->'expectedRevision')<>'number'
      or (p_input->>'expectedRevision') !~ '^[1-9][0-9]{0,15}$' then raise exception 'matrix_invalid'; end if;
    routine_id:=(p_input->>'routineId')::uuid; expected:=(p_input->>'expectedRevision')::bigint;
    -- Serialize definition edits with occurrence claim/dispatch validation.
    perform pg_advisory_xact_lock(hashtextextended(
      'atum.agent-routine:'||routine_id::text,228));
    select * into r from atum_private.agent_routines
      where owner=p_owner and assistant=a.id and id=routine_id for update;
    if not found then raise exception 'matrix_not_found'; end if;
    if r.revision<>expected then raise exception 'revision_conflict' using errcode='PT409'; end if;
  end if;

  if op in ('create','update') then
    if jsonb_typeof(p_input->'enabled')<>'boolean' or jsonb_typeof(p_input->'notifications')<>'boolean' then
      raise exception 'matrix_invalid'; end if;
    v_title:=btrim(p_input->>'title'); v_instruction:=btrim(p_input->>'instruction');
    v_schedule:=p_input->'schedule'; v_timezone:=p_input->>'timezone';
    v_enabled:=(p_input->>'enabled')::boolean; v_notifications:=(p_input->>'notifications')::boolean;
    if not atum_private.agent_routine_input(v_title,v_instruction,v_schedule,v_timezone) then
      raise exception 'matrix_invalid'; end if;
    v_next:=atum_private.agent_routine_next_at(v_schedule,v_timezone,clock_timestamp());
    -- A paused one-shot may remain as history after its time has passed.  It
    -- must acquire a future occurrence before it can be resumed.
    if v_enabled and v_next is null then raise exception 'matrix_invalid'; end if;
  end if;

  if (op='create' or op='run' or op='update' and v_enabled)
    and atum_private.agent_routine_legacy_state(a.principal)<>'clear' then
    raise exception 'matrix_denied' using detail='legacy_schedules_present';
  end if;

  if op='create' then
    perform pg_advisory_xact_lock(hashtextextended('atum.agent-routine-quota:'||a.id::text,228));
    if (select count(*) from atum_private.agent_routines where owner=p_owner and assistant=a.id)>=64 then
      raise exception 'matrix_quota' using errcode='PT409'; end if;
    insert into atum_private.agent_routines(owner,assistant,agent,title,instruction,schedule,timezone,
      enabled,notifications,next_run_at)
    values(p_owner,a.id,a.principal,v_title,v_instruction,v_schedule,v_timezone,
      v_enabled,v_notifications,v_next) returning * into r;
    result:=jsonb_build_object('profile','atum.agent-routines/1','routine',atum_private.agent_routine_json(r));
  elsif op='update' then
    if r.schedule is not distinct from v_schedule and r.timezone is not distinct from v_timezone
      and r.enabled=v_enabled then v_next:=r.next_run_at; end if;
    update atum_private.agent_routines set title=v_title,instruction=v_instruction,schedule=v_schedule,
      timezone=v_timezone,enabled=v_enabled,notifications=v_notifications,next_run_at=v_next,
      revision=revision+1,updated_at=clock_timestamp() where id=r.id returning * into r;
    result:=jsonb_build_object('profile','atum.agent-routines/1','routine',atum_private.agent_routine_json(r));
  elsif op='run' then
    update atum_private.agent_routines set manual_run_at=coalesce(manual_run_at,
      greatest(clock_timestamp(),last_claimed_at+interval '1 millisecond')),
      updated_at=clock_timestamp() where id=r.id returning * into r;
    result:=jsonb_build_object('profile','atum.agent-routines/1','routine',atum_private.agent_routine_json(r));
  else
    result:=jsonb_build_object('profile','atum.agent-routines/1','outcome','deleted',
      'routineId',r.id,'revision',r.revision);
    delete from atum_private.agent_routines where id=r.id;
  end if;

  insert into atum_private.agent_routine_requests(owner,request,assistant,routine,fingerprint,result)
    values(p_owner,request_id,a.id,coalesce(r.id,routine_id),fingerprint,result);
  return result;
end $$;

create function atum.matrix_agent_routine_runs(p_owner uuid,p_assistant uuid,p_routine uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants; r atum_private.agent_routines; runs jsonb;
begin
  a:=atum_private.matrix_owned_assistant(p_owner,p_assistant);
  select * into r from atum_private.agent_routines
    where owner=p_owner and assistant=a.id and id=p_routine;
  if not found then raise exception 'matrix_not_found'; end if;
  select coalesce(jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
    'occurrenceId',o.id,'scheduledAt',o.occurrence_at_ms,'state',o.state,'outcome',o.outcome,
    'skipReason',o.skip_reason,'publishedEvent',o.published_event)) order by o.occurrence_at_ms desc),'[]'::jsonb)
    into runs from (select * from atum_private.cloud_occurrences
      where agent=a.principal and schedule_id=atum_private.agent_routine_schedule_id(p_routine)
      order by occurrence_at_ms desc limit 20) o;
  return jsonb_build_object('profile','atum.agent-routine-runs/1','routineId',p_routine,'runs',runs);
end $$;

create function atum.cloud_controller_agent_routines(
  p_controller uuid,p_executor uuid,p_credential_digest text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants; routines jsonb; legacy_state text;
begin
  a:=atum_private.cloud_controller_assistant(p_controller,p_executor,p_credential_digest);
  legacy_state:=atum_private.agent_routine_legacy_state(a.principal);
  select coalesce(jsonb_agg(jsonb_build_object(
    'scheduleId',atum_private.agent_routine_schedule_id(r.id),
    'definitionDigest',atum_private.agent_routine_digest(r),
    'nextOccurrenceAt',floor(extract(epoch from atum_private.agent_routine_effective_at(r))*1000),
    'catchupWindowMs',case when r.schedule->>'kind'='once' then 120000 else 7200000 end,
    'title',r.title,'prompt',r.instruction,'notifications',r.notifications
  ) order by atum_private.agent_routine_effective_at(r),r.id),'[]'::jsonb) into routines
  from atum_private.agent_routines r where r.owner=a.owner_principal and r.assistant=a.id
    and legacy_state='clear' and atum_private.agent_routine_effective_at(r) is not null;
  return jsonb_build_object('profile','atum.controller-routines/1','agentPrincipal',a.principal,
    'legacyState',legacy_state,'routines',routines);
end $$;

create function atum.cloud_controller_agent_routine_inventory(
  p_controller uuid,p_executor uuid,p_credential_digest text,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants; schedule_item jsonb; generation bigint; schedules jsonb;
  schedule_count integer; schedules_digest text; current_row atum_private.agent_routine_inventory;
begin
  a:=atum_private.cloud_controller_assistant(p_controller,p_executor,p_credential_digest);
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or not atum_private.agent_routine_exact(p_input,array['profile','generation','schedules'])
    or p_input->>'profile'<>'atum.controller-routine-inventory/1'
    or jsonb_typeof(p_input->'generation')<>'number'
    or coalesce(p_input->>'generation','') !~ '^[0-9]{1,16}$'
    or (p_input->>'generation')::numeric>9007199254740991
    or jsonb_typeof(p_input->'schedules')<>'array'
    or jsonb_array_length(p_input->'schedules')>64 then raise exception 'matrix_invalid'; end if;
  generation:=(p_input->>'generation')::bigint; schedules:=p_input->'schedules';
  for schedule_item in select * from jsonb_array_elements(schedules) loop
    if not atum_private.agent_routine_exact(schedule_item,array['scheduleId','definitionDigest'])
      or coalesce(schedule_item->>'scheduleId','') !~ '^[A-Za-z0-9_-]{1,64}$'
      or coalesce(schedule_item->>'definitionDigest','') !~ '^[a-f0-9]{64}$' then
      raise exception 'matrix_invalid'; end if;
  end loop;
  if (select count(*) from jsonb_array_elements(schedules))
    <> (select count(distinct entry->>'scheduleId') from jsonb_array_elements(schedules) entry) then
    raise exception 'matrix_invalid'; end if;
  schedule_count:=jsonb_array_length(schedules);
  schedules_digest:=encode(extensions.digest(convert_to(schedules::text,'utf8'),'sha256'),'hex');
  insert into atum_private.agent_routine_inventory(
    agent,owner,assistant,home_generation,schedule_count,schedules_digest)
  values(a.principal,a.owner_principal,a.id,generation,schedule_count,schedules_digest)
  on conflict(agent) do update set owner=excluded.owner,assistant=excluded.assistant,
    home_generation=excluded.home_generation,schedule_count=excluded.schedule_count,
    schedules_digest=excluded.schedules_digest,observed_at=clock_timestamp()
    where excluded.home_generation>=atum_private.agent_routine_inventory.home_generation;
  select * into current_row from atum_private.agent_routine_inventory where agent=a.principal;
  return jsonb_build_object('profile','atum.controller-routine-inventory/1',
    'state',case when current_row.schedule_count=0 then 'clear' else 'present' end,
    'legacyCount',current_row.schedule_count,'generation',current_row.home_generation);
end $$;

create function atum_private.agent_routine_after_claim(p_input jsonb,p_result jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare routine_id uuid; occurrence atum_private.cloud_occurrences; r atum_private.agent_routines;
  at_ms bigint; manual_ms bigint; scheduled_ms bigint; claimed_ms bigint; next_at timestamptz;
begin
  if p_input->>'operation'<>'claim' or coalesce(p_input->>'scheduleId','')
    !~ '^ar_[0-9a-f]{32}$'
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
  manual_ms:=case when r.manual_run_at is null then null else floor(extract(epoch from r.manual_run_at)*1000) end;
  scheduled_ms:=case when r.next_run_at is null then null else floor(extract(epoch from r.next_run_at)*1000) end;
  claimed_ms:=case when r.last_claimed_at is null then null else floor(extract(epoch from r.last_claimed_at)*1000) end;
  if atum_private.agent_routine_digest(r)<>p_input->>'definitionDigest' then
    if occurrence.state='claimed' then
      update atum_private.cloud_occurrences set state='skipped',skip_reason='revoked',lease_token=null,
        updated_at=clock_timestamp() where id=occurrence.id returning * into occurrence;
      return atum_private.cloud_occurrence_json(occurrence);
    end if;
    return p_result;
  end if;
  -- Repeating the exact claim after a controller restart is idempotent even
  -- though the first claim already advanced the routine's next occurrence.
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
    else
      next_at:=atum_private.agent_routine_next_at(r.schedule,r.timezone,
        to_timestamp(at_ms/1000.0)+interval '1 millisecond');
      r.next_run_at:=next_at;
    end if;
  end if;
  update atum_private.agent_routines set enabled=r.enabled,next_run_at=r.next_run_at,
    manual_run_at=r.manual_run_at,last_claimed_at=to_timestamp(at_ms/1000.0),updated_at=clock_timestamp()
    where id=r.id;
  return p_result;
end $$;

create function atum_private.agent_routine_before_occurrence(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; routine_id uuid; occurrence_id uuid; schedule_id text;
  occurrence atum_private.cloud_occurrences; r atum_private.agent_routines;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or p_input->>'operation' not in ('claim','dispatch') then return null; end if;
  if p_input->>'operation'='claim' then
    schedule_id:=p_input->>'scheduleId';
    if schedule_id !~ '^ar_[0-9a-f]{32}$' then return null; end if;
    routine_id:=substring(schedule_id from 4)::uuid;
  else
    if coalesce(p_input->>'occurrenceId','') !~ '^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$'
      then return null; end if;
    select * into occurrence from atum_private.cloud_occurrences
      where id=(p_input->>'occurrenceId')::uuid;
    if not found or occurrence.schedule_id !~ '^ar_[0-9a-f]{32}$'
      then return null; end if;
    -- No routine state may change before the predecessor's exact dispatch
    -- envelope has been validated.
    if not atum_private.agent_routine_exact(p_input,
        array['operation','executorId','protocol','leaseToken','occurrenceId'])
      or p_input->'protocol' is distinct from '3'::jsonb
      or p_input->>'executorId' is distinct from p_executor::text
      or coalesce(p_input->>'leaseToken','') !~
        '^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$'
    then return null; end if;
    occurrence_id:=occurrence.id;
    routine_id:=substring(occurrence.schedule_id from 4)::uuid;
  end if;

  -- Mirror the predecessor occurrence authority's controller/enrollment
  -- binding without requiring an active enrollment. A revoking enrollment
  -- must still reach the predecessor so it can durably skip a claimed
  -- occurrence as revoked.
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    then raise exception 'matrix_denied'; end if;
  if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments
      where executor=p_executor and controller=p_controller))
    then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  select * into e from atum_private.cloud_enrollments
    where executor=p_executor and controller=p_controller for update;
  if not found or e.kind<>'cloud' then
    raise exception 'matrix_denied' using detail='not_eligible';
  end if;
  if p_input->>'operation'='dispatch' then
    select * into occurrence from atum_private.cloud_occurrences
      where agent=e.agent and id=occurrence_id for update;
    if not found then return null; end if;
  end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.agent-routine:'||routine_id::text,228));
  if p_input->>'operation'='claim' then return null; end if;

  -- A phone edit or pause after claim cannot run under the old request hash.
  -- Refuse it before the original occurrence authority reserves funds.
  select * into r from atum_private.agent_routines
    where id=routine_id and agent=e.agent;
  if not found or atum_private.agent_routine_digest(r)<>occurrence.definition_digest then
    if occurrence.state='claimed' then
      update atum_private.cloud_occurrences set state='skipped',skip_reason='revoked',lease_token=null,
        updated_at=clock_timestamp() where id=occurrence_id and state='claimed' returning * into occurrence;
      if not found then select * into occurrence from atum_private.cloud_occurrences where id=occurrence_id; end if;
    end if;
    return atum_private.cloud_occurrence_json(occurrence);
  end if;
  return null;
end $$;

alter function atum.cloud_controller_occurrence(uuid,text,uuid,jsonb) set schema atum_private;
alter function atum_private.cloud_controller_occurrence(uuid,text,uuid,jsonb)
  rename to cloud_controller_occurrence_pre_0230;
create function atum.cloud_controller_occurrence(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb; refused jsonb;
begin
  refused:=atum_private.agent_routine_before_occurrence(
    p_controller,p_credential_digest,p_executor,p_input);
  if refused is not null then return refused; end if;
  result:=atum_private.cloud_controller_occurrence_pre_0230(
    p_controller,p_credential_digest,p_executor,p_input);
  return atum_private.agent_routine_after_claim(p_input,result);
end $$;

revoke all on function atum_private.agent_routine_exact(jsonb,text[]),
  atum_private.agent_routine_schedule_valid(jsonb),
  atum_private.agent_routine_schedule_id(uuid),
  atum_private.agent_routine_legacy_state(uuid),
  atum_private.agent_routine_next_at(jsonb,text,timestamptz),
  atum_private.agent_routine_effective_at(atum_private.agent_routines),
  atum_private.agent_routine_digest(atum_private.agent_routines),
  atum_private.agent_routine_json(atum_private.agent_routines),
  atum_private.agent_routine_input(text,text,jsonb,text),
  atum_private.agent_routine_after_claim(jsonb,jsonb),
  atum_private.agent_routine_before_occurrence(uuid,text,uuid,jsonb),
  atum_private.cloud_controller_occurrence_pre_0230(uuid,text,uuid,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.matrix_agent_routines(uuid,uuid),
  atum.matrix_agent_routine_mutate(uuid,uuid,jsonb),
  atum.matrix_agent_routine_runs(uuid,uuid,uuid),
  atum.cloud_controller_agent_routines(uuid,uuid,text),
  atum.cloud_controller_agent_routine_inventory(uuid,uuid,text,jsonb),
  atum.cloud_controller_occurrence(uuid,text,uuid,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.matrix_agent_routines(uuid,uuid),
  atum.matrix_agent_routine_mutate(uuid,uuid,jsonb),
  atum.matrix_agent_routine_runs(uuid,uuid,uuid),
  atum.cloud_controller_agent_routines(uuid,uuid,text),
  atum.cloud_controller_agent_routine_inventory(uuid,uuid,text,jsonb),
  atum.cloud_controller_occurrence(uuid,text,uuid,jsonb) to service_role;

commit;
