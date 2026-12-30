-- A routine rotation whose provider outcome is unknown must not kill the
-- identity. MAS regenerate keeps the same personal session; only its access
-- token changes, and an unreturned token never leaves Shell memory. So when a
-- rotate cannot finish, the current session stays the executor's session and
-- the next cycle rotates again before expiry.
--
-- 0321 (Company AI), 0197 (shared channel-room manager) and 0231 (project
-- reader) only offered `session_abandon`, which revokes the live session and
-- makes the identity terminal (`attention` / `recovery_needed`). This adds the
-- missing closed outcome to the same session-operation state machines:
--   * Company AI: one more terminal operation state, `retained`.
--   * Manager/reader: the pending operation is cleared, the session row stays.
-- Company AI rotations begin through a fenced rotate-begin that also resolves a
-- rotate left pending by a dead request (superseded epoch, or older than any
-- request can live) and admits a same-session regenerate after the recorded
-- expiry: MAS regenerate keeps the session ID, so an expired token is renewed,
-- not replaced. Create, real revocation and 0321 session_begin stay unchanged.
-- No existing function body is replaced.
begin;
set local lock_timeout = '10s';

do $guard$
begin
  if to_regclass('atum_private.company_ai_session_operations') is null
    or to_regclass('atum_private.company_channel_manager') is null
    or to_regclass('atum_private.company_project_readers') is null
    or to_regprocedure('atum.company_ai_controller(uuid,text,uuid,text,jsonb)') is null
    or to_regprocedure('atum.company_ai_identity_recover(text,uuid,uuid,uuid,uuid,text)') is null
  then
    raise exception '0391 refused: apply 0197, 0231, 0321 and 0388 first';
  end if;
  if to_regprocedure('atum.company_ai_session_retain(uuid,text,uuid,jsonb)') is not null
    or exists(select 1 from information_schema.columns where table_schema='atum_private'
      and table_name in ('company_channel_manager','company_project_readers')
      and column_name='session_operation_at')
  then
    raise exception '0391 refused: already applied or partial 0391 state';
  end if;
end
$guard$;

-- `retained`: the rotate was abandoned and the session it would have rotated is
-- still the executor's session. It is closed (0388 treats only pending and
-- uncertain as unresolved) and names the kept session.
alter table atum_private.company_ai_session_operations
  drop constraint company_ai_session_operations_state_check,
  add constraint company_ai_session_operations_state_check
    check(state in ('pending','committed','uncertain','revoked','retained')),
  add constraint company_ai_session_operations_retained_check
    check(state<>'retained' or action='rotate' and session_id is not null);

-- When a Shell request dies between begin and its outcome, nothing clears the
-- pending operation and every later begin is refused. The begin time lets the
-- next cycle take over an operation no live request can still own.
alter table atum_private.company_channel_manager add column session_operation_at timestamptz;
alter table atum_private.company_project_readers add column session_operation_at timestamptz;
-- A pending operation that predates 0391 has no begin time: count it from now
-- (conservative), so takeover waits the full window. A NULL age never counts as stale.
update atum_private.company_channel_manager set session_operation_at=clock_timestamp()
  where session_operation is not null;
update atum_private.company_project_readers set session_operation_at=clock_timestamp()
  where session_operation is not null;

create function atum_private.session_operation_stamp() returns trigger
language plpgsql set search_path=pg_catalog,pg_temp as $$
begin
  if new.session_operation is distinct from old.session_operation then
    new.session_operation_at:=case when new.session_operation is null then null else clock_timestamp() end;
  end if;
  return new;
end $$;
create trigger company_channel_manager_session_operation_stamp
  before update of session_operation on atum_private.company_channel_manager
  for each row execute function atum_private.session_operation_stamp();
create trigger company_project_readers_session_operation_stamp
  before update of session_operation on atum_private.company_project_readers
  for each row execute function atum_private.session_operation_stamp();

-- p_input: {schemaVersion:1, operationId, sessionId, stale}. `stale=false` is the
-- request that owns the operation; `stale=true` takes over only an operation
-- older than any Shell request can live (6 minutes; the longest Shell function
-- limit is 300 s, and controllers rotate in the last 15 minutes of a 1-hour
-- session). Lease-free like session_abandon: cleanup must work after the lease
-- is withdrawn.
create function atum_private.session_retain_input(p_input jsonb) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select p_input is not null and jsonb_typeof(p_input)='object'
    and (select count(*) from jsonb_object_keys(p_input))=4
    and p_input->'schemaVersion'='1'::jsonb
    and jsonb_typeof(p_input->'operationId')='string'
    and p_input->>'operationId' ~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    and jsonb_typeof(p_input->'sessionId')='string'
    and p_input->>'sessionId' ~ '^[A-Za-z0-9]{1,255}$'
    and jsonb_typeof(p_input->'stale')='boolean'
$$;

create function atum.company_ai_session_retain(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum_private.company_ai_agents; x atum.matrix_executors;
  op atum_private.company_ai_session_operations; now_at timestamptz:=clock_timestamp();
begin
  if not atum_private.session_retain_input(p_input)
    or not atum_private.cloud_controller_current(p_controller,p_credential_digest) then
    raise exception 'matrix_denied';
  end if;
  -- Same lock order as company_ai_controller: agent, executor, operation.
  select agent_row.* into a from atum_private.company_ai_agents agent_row
    join atum_private.cloud_enrollments e on e.executor=agent_row.executor
      and e.controller=p_controller and e.kind='company_ai'
    where agent_row.executor=p_executor for update of agent_row;
  if not found then raise exception 'matrix_denied'; end if;
  select * into x from atum.matrix_executors where id=p_executor for update;
  select * into op from atum_private.company_ai_session_operations
    where operation=(p_input->>'operationId')::uuid and executor=p_executor for update;
  if not found or op.action<>'rotate' then raise exception 'matrix_denied'; end if;
  if op.state='retained' and op.session_id=p_input->>'sessionId' then
    return jsonb_build_object('schemaVersion',1,'retained',true);
  end if;
  if op.state<>'pending' or x.state<>'rotating' or x.operation_id is distinct from op.operation
    or x.session_id is distinct from p_input->>'sessionId' then raise exception 'matrix_denied'; end if;
  if (p_input->>'stale')::boolean and op.created_at>now_at-interval '6 minutes' then
    return jsonb_build_object('schemaVersion',1,'retained',false);
  end if;
  update atum_private.company_ai_session_operations set state='retained',session_id=x.session_id,
    updated_at=now_at where operation=op.operation;
  update atum.matrix_executors set state='active',updated_at=now_at where id=p_executor;
  return jsonb_build_object('schemaVersion',1,'retained',true);
end $$;

-- Company AI rotate begin, the same input and response as 0321 session_begin
-- for operation=rotate, fenced by the same controller credential and lease term.
-- Differences, both about a session that is still ours:
--   * a pending rotate no live request can still own (older than 6 minutes, past
--     the 300 s Shell function limit) is retained first, whatever its epoch. An
--     old-epoch operation can never commit (0321 answers its later begins with a
--     conflict), but its request may still reach MAS: taking it over early would
--     let that delayed regenerate revoke the token a newer rotation delivered.
--     A younger pending rotate of any epoch is replayed, never driven twice;
--   * the recorded expiry does not refuse the rotate. Regenerate keeps the
--     session ID, so a rotation that could not finish before expiry renews it.
create function atum.company_ai_session_rotate_begin(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum_private.company_ai_agents; x atum.matrix_executors;
  op atum_private.company_ai_session_operations; now_at timestamptz:=clock_timestamp();
  v_assignment_epoch bigint; v_home_epoch bigint;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or not atum_private.cloud_controller_current(p_controller,p_credential_digest) then
    raise exception 'matrix_denied';
  end if;
  if not atum_private.json_keys_exact(p_input,array['schemaVersion','operation','assignmentEpoch',
      'homeEpoch','holderId','leaseToken','storeGeneration'])
    or p_input->'schemaVersion' is distinct from '1'::jsonb
    or p_input->'operation' is distinct from '"rotate"'::jsonb
    or atum_private.json_int(p_input->'assignmentEpoch',1,9007199254740991) is null
    or atum_private.json_int(p_input->'homeEpoch',1,9007199254740991) is null
    or atum_private.json_int(p_input->'storeGeneration',1,9007199254740991) is null
    or not atum_private.json_uuid(p_input->'holderId')
    or jsonb_typeof(p_input->'leaseToken') is distinct from 'string'
    or length(p_input->>'leaseToken') not between 32 and 512
    or p_input->>'leaseToken' !~ '^[A-Za-z0-9_-]+$' then raise exception 'matrix_invalid'; end if;
  -- Same lock order as company_ai_controller: agent, executor, term, operation.
  select agent_row.* into a from atum_private.company_ai_agents agent_row
    join atum_private.cloud_enrollments e on e.executor=agent_row.executor
      and e.controller=p_controller and e.kind='company_ai'
    where agent_row.executor=p_executor for update of agent_row;
  if not found then raise exception 'matrix_denied'; end if;
  select * into x from atum.matrix_executors where id=p_executor for update;
  v_assignment_epoch:=(p_input->>'assignmentEpoch')::bigint;
  v_home_epoch:=(p_input->>'homeEpoch')::bigint;
  perform atum_private.company_ai_assert_term(p_controller,p_credential_digest,p_executor,
    v_assignment_epoch,v_home_epoch,(p_input->>'holderId')::uuid,p_input->>'leaseToken');
  if (p_input->>'storeGeneration')::bigint<>1 then raise exception 'matrix_denied'; end if;
  select * into op from atum_private.company_ai_session_operations
    where executor=p_executor and state='pending' for update;
  if found then
    if op.action='rotate' and x.state='rotating' and x.operation_id=op.operation and x.session_id is not null
      and op.created_at<=now_at-interval '6 minutes' then
      update atum_private.company_ai_session_operations set state='retained',session_id=x.session_id,
        updated_at=now_at where operation=op.operation;
      update atum.matrix_executors set state='active',updated_at=now_at where id=p_executor
        returning * into x;
    elsif op.action='rotate' then
      return atum_private.company_ai_binding_private(a)||jsonb_build_object(
        'operationId',op.operation,'action','rotate','providerAllowed',false);
    else
      raise exception 'matrix_request_conflict' using errcode='PT409';
    end if;
  end if;
  if x.state<>'active' or x.session_id is null then raise exception 'matrix_denied'; end if;
  insert into atum_private.company_ai_session_operations(
    executor,action,assignment_epoch,home_epoch,store_generation
  ) values(p_executor,'rotate',v_assignment_epoch,v_home_epoch,1) returning * into op;
  update atum.matrix_executors set state='rotating',operation_id=op.operation,updated_at=now_at
    where id=p_executor;
  return atum_private.company_ai_binding_private(a)||jsonb_build_object(
    'operationId',op.operation,'action','rotate','providerAllowed',true);
end $$;

create function atum.company_channel_manager_session_retain(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare m atum_private.company_channel_manager; now_at timestamptz:=clock_timestamp();
begin
  if not atum_private.session_retain_input(p_input)
    or not atum_private.cloud_controller_current(p_controller,p_credential_digest) then
    raise exception 'matrix_denied';
  end if;
  select * into m from atum_private.company_channel_manager
    where singleton and executor=p_executor and controller=p_controller for update;
  if not found or m.session_operation is distinct from (p_input->>'operationId')::uuid
    or m.session_action is distinct from 'rotate' or m.session_state<>'rotating'
    or m.session_id is distinct from p_input->>'sessionId' then raise exception 'matrix_denied'; end if;
  if (p_input->>'stale')::boolean
    and (m.session_operation_at is null or m.session_operation_at>now_at-interval '6 minutes') then
    return jsonb_build_object('schemaVersion',1,'retained',false);
  end if;
  update atum_private.company_channel_manager set session_state='active',
    session_operation=null,session_action=null where singleton;
  return jsonb_build_object('schemaVersion',1,'retained',true);
end $$;

create function atum.company_project_reader_session_retain(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_project_readers; now_at timestamptz:=clock_timestamp();
begin
  if not atum_private.session_retain_input(p_input)
    or not atum_private.cloud_controller_current(p_controller,p_credential_digest) then
    raise exception 'matrix_denied';
  end if;
  select * into r from atum_private.company_project_readers
    where executor=p_executor and controller=p_controller for update;
  if not found or r.session_operation is distinct from (p_input->>'operationId')::uuid
    or r.session_action is distinct from 'rotate' or r.session_state<>'rotating'
    or r.session_id is distinct from p_input->>'sessionId' then raise exception 'matrix_denied'; end if;
  if (p_input->>'stale')::boolean
    and (r.session_operation_at is null or r.session_operation_at>now_at-interval '6 minutes') then
    return jsonb_build_object('schemaVersion',2,'retained',false);
  end if;
  update atum_private.company_project_readers set session_state='active',
    session_operation=null,session_action=null where executor=p_executor;
  return jsonb_build_object('schemaVersion',2,'retained',true);
end $$;

revoke all on function atum_private.session_operation_stamp(),
  atum_private.session_retain_input(jsonb),
  atum.company_ai_session_retain(uuid,text,uuid,jsonb),
  atum.company_ai_session_rotate_begin(uuid,text,uuid,jsonb),
  atum.company_channel_manager_session_retain(uuid,text,uuid,jsonb),
  atum.company_project_reader_session_retain(uuid,text,uuid,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.company_ai_session_retain(uuid,text,uuid,jsonb),
  atum.company_ai_session_rotate_begin(uuid,text,uuid,jsonb),
  atum.company_channel_manager_session_retain(uuid,text,uuid,jsonb),
  atum.company_project_reader_session_retain(uuid,text,uuid,jsonb)
  to service_role;

commit;
