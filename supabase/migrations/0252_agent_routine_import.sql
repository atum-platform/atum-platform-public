-- 0252: the one-time, receipted import of a home's old scheduled jobs (atum.agent-routines/1.3 `import`).
--
-- A home that predates the routines list may still hold live jobs in Hermes's own cron store. Until they are
-- moved, 0230's legacy gate keeps the list read-only for the agent (create/run/enable denied). The cloud controller
-- reads those jobs from the home and sends them here as drafts; this function turns every one into a PAUSED routine
-- (enabled=false, whatever the home job's state was: the owner turns on the ones they want from the card) and
-- writes a durable receipt, in ONE transaction, so a crash leaves all of it or none of it. Jobs the cloud cannot
-- represent (a schedule finer than an hour, a script, ...) arrive as `unsupported` drafts and are recorded with the
-- reason, never dropped. Allowed while the inventory is `present`: it only adds disabled rows, so nothing can run twice.
-- The controller then disables the home jobs and reports an empty inventory.
--
-- Idempotent per (agent, home job id): a repeat returns the first routine id and creates nothing, so a restarted
-- or second controller cannot import twice. Same requestId + same bytes replays the stored result (0230's request
-- ledger). `unsupported` and `invalid` outcomes are final; `quota` is not recorded and may be imported later.
--
-- Enable-on-clear: a draft with enableOnClear=true is enabled the first time the inventory write reports an empty
-- home, only while its routine is still disabled and unedited (revision 1); the flag is then spent. Done by a trigger
-- on the inventory table, so 0230's inventory body is not replaced (same approach as 0250's seed).
--
-- Depends on 0230 (routines) and 0250 (command route). Rollback: supabase/rollbacks/0252_agent_routine_import.down.sql.
begin;

do $$ begin
  if to_regprocedure('atum.cloud_controller_agent_routine_command(uuid,uuid,text,jsonb)') is null
    or to_regprocedure('atum.matrix_agent_routine_mutate(uuid,uuid,jsonb)') is null
    or to_regclass('atum_private.agent_routine_inventory') is null then
    raise exception '0252 refused: 0230 (agent routines) and 0250 (routine commands) must be applied first';
  end if;
end $$;

create table atum_private.agent_routine_imports (
  receipt uuid primary key default gen_random_uuid(),
  agent uuid not null references atum.principals(id) on delete cascade,
  owner uuid not null references atum.principals(id) on delete restrict,
  assistant uuid not null references atum.assistants(id) on delete cascade,
  home_generation bigint not null check (home_generation between 0 and 9007199254740991),
  request uuid not null,
  created_at timestamptz not null default clock_timestamp()
);
create index agent_routine_imports_agent on atum_private.agent_routine_imports(agent,created_at);
alter table atum_private.agent_routine_imports enable row level security;
revoke all on atum_private.agent_routine_imports from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- One row per home job ever imported or finally skipped. No foreign key to the routine: the receipt outlives it.
create table atum_private.agent_routine_import_items (
  agent uuid not null references atum.principals(id) on delete cascade,
  home_job text not null check (home_job ~ '^[A-Za-z0-9_-]{1,64}$'),
  receipt uuid not null references atum_private.agent_routine_imports(receipt) on delete cascade,
  outcome text not null check (outcome in ('imported','unsupported','invalid')),
  routine uuid,
  title text not null check (char_length(title) between 1 and 120),
  note text check (note is null or char_length(note) between 1 and 400),
  enable_on_clear boolean not null default false,
  created_at timestamptz not null default clock_timestamp(),
  primary key(agent,home_job),
  check ((outcome='imported')=(routine is not null)),
  check (outcome='imported' or note is not null),
  check (outcome='imported' or not enable_on_clear)
);
create index agent_routine_import_items_pending on atum_private.agent_routine_import_items(agent) where enable_on_clear;
alter table atum_private.agent_routine_import_items enable row level security;
revoke all on atum_private.agent_routine_import_items from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum_private.agent_routine_import_result(p_operation text,p_outcome text,p_reason text)
returns jsonb language sql immutable set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('profile','atum.agent-routine-command-result/1','operation',p_operation,
    'outcome',p_outcome,'reason',p_reason);
$$;

create function atum_private.agent_routine_import_draft_valid(p_draft jsonb)
returns boolean language plpgsql stable set search_path=pg_catalog,pg_temp as $$
begin
  if p_draft is null or jsonb_typeof(p_draft)<>'object' or jsonb_typeof(p_draft->'homeJobId')<>'string'
    or (p_draft->>'homeJobId') !~ '^[A-Za-z0-9_-]{1,64}$' then return false; end if;
  if atum_private.agent_routine_exact(p_draft,array['homeJobId','title','unsupportedReason']) then
    return jsonb_typeof(p_draft->'title')='string' and jsonb_typeof(p_draft->'unsupportedReason')='string';
  end if;
  return atum_private.agent_routine_exact(p_draft,array['homeJobId','title','instruction','schedule','timezone',
      'notifications','enableOnClear'])
    and jsonb_typeof(p_draft->'title')='string' and jsonb_typeof(p_draft->'instruction')='string'
    and jsonb_typeof(p_draft->'timezone')='string' and jsonb_typeof(p_draft->'notifications')='boolean'
    and jsonb_typeof(p_draft->'enableOnClear')='boolean';
end $$;

create function atum.cloud_controller_agent_routine_import(
  p_controller uuid,p_executor uuid,p_credential_digest text,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants; request_id uuid; generation bigint; prior atum_private.agent_routine_requests;
  fingerprint text; draft jsonb; job text; title text; existing atum_private.agent_routine_import_items;
  r atum_private.agent_routines; v_receipt uuid; v_next timestamptz; v_count integer; v_seen text[]:='{}';
  v_note text; imported jsonb:='[]'; skipped jsonb:='[]'; result jsonb; latest bigint;
begin
  -- Owner, assistant and agent come from the authenticated executor binding and nothing else.
  a:=atum_private.cloud_controller_assistant(p_controller,p_executor,p_credential_digest);
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or not atum_private.agent_routine_exact(p_input,array['profile','operation','requestId','generation','jobs'])
    or p_input->>'profile' is distinct from 'atum.agent-routine-command/1'
    or p_input->>'operation' is distinct from 'import'
    or coalesce(p_input->>'requestId','') !~ '^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$'
    or jsonb_typeof(p_input->'generation')<>'number' or coalesce(p_input->>'generation','') !~ '^[0-9]{1,16}$'
    or (p_input->>'generation')::numeric>9007199254740991
    or jsonb_typeof(p_input->'jobs')<>'array' or jsonb_array_length(p_input->'jobs') not between 1 and 16 then
    return atum_private.agent_routine_import_result('import','error','invalid'); end if;
  for draft in select * from jsonb_array_elements(p_input->'jobs') loop
    if not atum_private.agent_routine_import_draft_valid(draft) or (draft->>'homeJobId')=any(v_seen) then
      return atum_private.agent_routine_import_result('import','error','invalid'); end if;
    v_seen:=array_append(v_seen,draft->>'homeJobId');
  end loop;
  request_id:=(p_input->>'requestId')::uuid; generation:=(p_input->>'generation')::bigint;
  fingerprint:=encode(extensions.digest(convert_to(p_input::text,'utf8'),'sha256'),'hex');

  perform pg_advisory_xact_lock(hashtextextended(
    'atum.agent-routine-request:'||a.owner_principal::text||':'||request_id::text,228));
  select * into prior from atum_private.agent_routine_requests
    where owner=a.owner_principal and request=request_id for update;
  if found then
    if prior.assistant<>a.id or prior.fingerprint<>fingerprint then
      return atum_private.agent_routine_command_refused('import','request_conflict'); end if;
    return prior.result;
  end if;

  -- A home read before the latest inventory report may list jobs that changed since: read it again.
  select i.home_generation into latest from atum_private.agent_routine_inventory i where i.agent=a.principal;
  if latest is not null and generation<latest then
    return atum_private.agent_routine_command_refused('import','stale_generation'); end if;

  -- The same mutexes as an owner/agent create: the quota count and the inserts are one decision, and two
  -- controllers importing the same agent serialize.
  perform pg_advisory_xact_lock(hashtextextended('atum.agent-routine-import:'||a.principal::text,228));
  perform pg_advisory_xact_lock(hashtextextended('atum.agent-routine-quota:'||a.id::text,228));
  insert into atum_private.agent_routine_imports(agent,owner,assistant,home_generation,request)
    values(a.principal,a.owner_principal,a.id,generation,request_id) returning receipt into v_receipt;

  for draft in select * from jsonb_array_elements(p_input->'jobs') loop
    job:=draft->>'homeJobId';
    select * into existing from atum_private.agent_routine_import_items where agent=a.principal and home_job=job;
    if found then
      if existing.outcome='imported' then
        imported:=imported||jsonb_build_array(jsonb_build_object('homeJobId',job,'routineId',existing.routine));
      else
        skipped:=skipped||jsonb_build_array(jsonb_build_object('homeJobId',job,'reason',existing.outcome,'note',existing.note));
      end if;
      continue;
    end if;
    title:=btrim(draft->>'title');
    if draft ? 'unsupportedReason' then
      v_note:=btrim(draft->>'unsupportedReason');
      if char_length(title) between 1 and 120 and title !~ '[\x00-\x1F\x7F]'
        and char_length(v_note) between 1 and 400 and v_note !~ '[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]' then
        insert into atum_private.agent_routine_import_items(agent,home_job,receipt,outcome,title,note)
          values(a.principal,job,v_receipt,'unsupported',title,v_note);
        skipped:=skipped||jsonb_build_array(jsonb_build_object('homeJobId',job,'reason','unsupported','note',v_note));
      else
        v_note:='The old job could not be read as a task.';
        insert into atum_private.agent_routine_import_items(agent,home_job,receipt,outcome,title,note)
          values(a.principal,job,v_receipt,'invalid',left(coalesce(nullif(title,''),'Scheduled task'),120),v_note);
        skipped:=skipped||jsonb_build_array(jsonb_build_object('homeJobId',job,'reason','invalid','note',v_note));
      end if;
      continue;
    end if;
    if not atum_private.agent_routine_input(title,btrim(draft->>'instruction'),draft->'schedule',draft->>'timezone') then
      v_note:='The old job could not be read as a task.';
      insert into atum_private.agent_routine_import_items(agent,home_job,receipt,outcome,title,note)
        values(a.principal,job,v_receipt,'invalid',left(coalesce(nullif(title,''),'Scheduled task'),120),v_note);
      skipped:=skipped||jsonb_build_array(jsonb_build_object('homeJobId',job,'reason','invalid','note',v_note));
      continue;
    end if;
    select count(*) into v_count from atum_private.agent_routines where owner=a.owner_principal and assistant=a.id;
    if v_count>=64 then
      skipped:=skipped||jsonb_build_array(jsonb_build_object('homeJobId',job,'reason','quota',
        'note','The schedule list is full (64 tasks), so this old job was not moved.'));
      continue;
    end if;
    -- Paused on arrival. A paused one-shot whose time has passed may remain as history (0230), so a null next run is fine.
    v_next:=atum_private.agent_routine_next_at(draft->'schedule',draft->>'timezone',clock_timestamp());
    insert into atum_private.agent_routines(owner,assistant,agent,title,instruction,schedule,timezone,
      enabled,notifications,next_run_at)
    values(a.owner_principal,a.id,a.principal,title,btrim(draft->>'instruction'),draft->'schedule',draft->>'timezone',
      false,(draft->>'notifications')::boolean,v_next) returning * into r;
    insert into atum_private.agent_routine_import_items(agent,home_job,receipt,outcome,routine,title,enable_on_clear)
      values(a.principal,job,v_receipt,'imported',r.id,title,(draft->>'enableOnClear')::boolean);
    imported:=imported||jsonb_build_array(jsonb_build_object('homeJobId',job,'routineId',r.id));
  end loop;

  result:=jsonb_build_object('profile','atum.agent-routine-command-result/1','operation','import',
    'receiptId',v_receipt,'generation',generation,'imported',imported,'skipped',skipped);
  insert into atum_private.agent_routine_requests(owner,request,assistant,routine,fingerprint,result)
    values(a.owner_principal,request_id,a.id,null,fingerprint,result);
  return result;
end $$;

-- Enable-on-clear. Best effort: a failure here must never fail the controller's inventory report.
create function atum_private.agent_routine_import_enable_on_clear() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare item record; r atum_private.agent_routines; v_next timestamptz;
begin
  if new.schedule_count<>0 then return null; end if;
  begin
    for item in select * from atum_private.agent_routine_import_items where agent=new.agent and enable_on_clear
      order by created_at,home_job loop
      perform pg_advisory_xact_lock(hashtextextended('atum.agent-routine:'||item.routine::text,228));
      select * into r from atum_private.agent_routines where id=item.routine and agent=new.agent for update;
      -- Only a routine nobody has touched: the owner's choice always wins.
      if found and not r.enabled and r.revision=1 then
        v_next:=atum_private.agent_routine_next_at(r.schedule,r.timezone,clock_timestamp());
        if v_next is not null then
          update atum_private.agent_routines set enabled=true,next_run_at=v_next,revision=revision+1,
            updated_at=clock_timestamp() where id=r.id;
        end if;
      end if;
      update atum_private.agent_routine_import_items set enable_on_clear=false
        where agent=item.agent and home_job=item.home_job;
    end loop;
  exception when others then
    raise warning '0252: enable-on-clear failed: %',sqlerrm;
  end;
  return null;
end $$;
create trigger agent_routine_import_after_inventory
  after insert or update on atum_private.agent_routine_inventory
  for each row execute function atum_private.agent_routine_import_enable_on_clear();

revoke all on function atum_private.agent_routine_import_result(text,text,text),
  atum_private.agent_routine_import_draft_valid(jsonb),
  atum_private.agent_routine_import_enable_on_clear()
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.cloud_controller_agent_routine_import(uuid,uuid,text,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.cloud_controller_agent_routine_import(uuid,uuid,text,jsonb) to service_role;

commit;
