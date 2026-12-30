-- Where an agent answers (S1 "one agent everywhere", build plan §3.1; contract
-- spec/cloud-answering/v1). Reserved as 0174 in C0, renumbered 0179 because 0174-0177 are
-- authored on other branches (Company's project turns, people's Matrix IDs) and 0178 is
-- WS-5's workspace transactions.
--
-- An agent answers `local` (today: a Mac holds the lease) or `cloud` (the hosted brain).
-- Switching to `cloud` fences the five local-only public entry points, so a Mac can no
-- longer lease, claim or begin for that agent. Pure add-on guards, nothing else:
--   * atum_private.matrix_executor_lease_selected, atum_private.matrix_invocation_selected,
--     atum.cloud_controller_lease and atum.cloud_controller_invocation are NOT redefined.
--     supabase/tests/0179_cloud_answering_mode.test.sql asserts their bodies are 0168's.
--   * The five entry points become plpgsql wrappers that resolve the agent (no row lock),
--     take pg_advisory_xact_lock_shared('atum.answering:'||agent) BEFORE any row lock, refuse
--     when the agent answers in the cloud, and otherwise make exactly the call their previous
--     body made. matrix_local_executor_begin's 0168 body moves, byte for byte, into
--     atum_private.matrix_local_executor_begin_inner.
--   * A lease refusal is the existing {held:false, reason:'not_eligible'}; a claim or an
--     enrollment raises matrix_denied with DETAIL cloud_answering. A begin with action
--     'revoke' is never fenced: it only withdraws authority, and both this switch's own MAS
--     session cleanup and a Mac's sign-out depend on it.
--   * atum.matrix_agent_set_answering_mode takes the same advisory lock exclusively, then the
--     owner serial (0159), then rows. A local call already inside its inner function finishes
--     first; every later call sees `cloud`. Shared guard locks never block each other.
-- The six live agents and the default assistant stay `local`, so for them every entry point
-- returns exactly what it returned before.
-- Rollback: supabase/rollbacks/0179_cloud_answering_mode.down.sql.
begin;

alter table atum.matrix_agents add column answering_mode text not null default 'local'
  check (answering_mode in ('local','cloud'));
alter table atum.matrix_agents add column answering_mode_changed_at timestamptz;

-- One row per switch, for the owner's audit. No prompt content, no credential.
create table atum_private.matrix_answering_changes (
  id bigint generated always as identity primary key,
  owner uuid not null references atum.principals(id) on delete restrict,
  agent uuid not null references atum.principals(id) on delete restrict,
  from_mode text not null check (from_mode in ('local','cloud')),
  to_mode text not null check (to_mode in ('local','cloud')),
  revoked_executors integer not null check (revoked_executors >= 0),
  changed_at timestamptz not null
);
create index matrix_answering_changes_agent on atum_private.matrix_answering_changes(agent,changed_at);
alter table atum_private.matrix_answering_changes enable row level security;
revoke all on atum_private.matrix_answering_changes from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- The agent an entry point acts for, read without a row lock (a row lock here would
-- precede the advisory lock and could deadlock with a switch). Null: nothing to fence.
create function atum_private.matrix_answering_executor_agent(p_owner uuid,p_executor text) returns uuid
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select x.agent from atum.matrix_executors x
  where x.owner=p_owner and x.id=case when p_executor ~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
    then p_executor::uuid end;
$$;
-- Enrollment: an existing executor keeps its agent; a new one serves the named agent, or
-- the person's default agent (0146, 0150).
create function atum_private.matrix_answering_begin_agent(p_owner uuid,p_executor uuid,p_agent uuid) returns uuid
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select coalesce(
    (select x.agent from atum.matrix_executors x where x.id=p_executor and x.owner=p_owner),
    p_agent,
    (select m.principal from atum.matrix_agents m join atum.assistants s on s.principal=m.principal and s.owner_principal=m.owner
      where m.owner=p_owner and m.app_id is null and s.is_default and s.status='active'));
$$;
-- True when the agent answers in the cloud. The shared lock comes first, before any row
-- lock the caller's inner function takes; READ COMMITTED gives the next statement a fresh
-- snapshot, so a switch that committed while this waited is seen.
create function atum_private.matrix_answering_fenced(p_agent uuid) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if p_agent is null then return false; end if;
  perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
  return exists(select 1 from atum.matrix_agents where principal=p_agent and answering_mode='cloud');
end $$;

-- ── The five local-only entry points ─────────────────────────────────────────────────
create or replace function atum.matrix_executor_lease(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if atum_private.matrix_answering_fenced(atum_private.matrix_answering_executor_agent(p_owner,p_input->>'executorId')) then
    return jsonb_build_object('held',false,'reason','not_eligible');
  end if;
  return atum_private.matrix_executor_lease_selected(p_owner,p_input,false,null);
end $$;

create or replace function atum.matrix_invocation(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if atum_private.matrix_answering_fenced(atum_private.matrix_answering_executor_agent(p_owner,p_input->>'executorId')) then
    raise exception 'matrix_denied' using detail='cloud_answering';
  end if;
  return atum_private.matrix_invocation_selected(p_owner,p_input,false);
end $$;

create or replace function atum.matrix_executor_begin(p_owner uuid,p_executor uuid,p_action text)
returns jsonb language plpgsql security invoker set search_path='' as $$
begin
  if p_action='enroll' and atum_private.matrix_answering_fenced(atum_private.matrix_answering_begin_agent(p_owner,p_executor,null)) then
    raise exception 'matrix_denied' using detail='cloud_answering';
  end if;
  return atum.matrix_participant_executor_begin(p_owner,p_executor,p_action,null,null);
end $$;

create or replace function atum.matrix_agent_executor_begin(p_owner uuid,p_agent uuid,p_executor uuid,p_action text)
returns jsonb language plpgsql security invoker set search_path = pg_catalog, pg_temp as $$
begin
  if p_action='enroll' and atum_private.matrix_answering_fenced(atum_private.matrix_answering_begin_agent(p_owner,p_executor,p_agent)) then
    raise exception 'matrix_denied' using detail='cloud_answering';
  end if;
  return atum_private.matrix_executor_begin(p_owner,p_executor,p_action,null,null,p_agent);
end $$;

-- 0168's body, unchanged.
create function atum_private.matrix_local_executor_begin_inner(p_owner uuid,p_executor uuid,p_action text,p_agent uuid,p_host_device text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r jsonb;
begin
  if p_action<>'enroll' or p_action is null or p_host_device is null or p_host_device !~ '^[!-~]{1,255}$'
    then raise exception 'matrix_invalid'; end if;
  if exists(select 1 from atum.matrix_executors where id=p_executor and kind<>'local') then raise exception 'matrix_denied'; end if;
  r:=atum_private.matrix_executor_begin(p_owner,p_executor,p_action,null,null,p_agent);
  if r->>'action'='create' then
    update atum.matrix_executors set host_device=p_host_device where id=p_executor and owner=p_owner and kind='local';
  end if;
  return r;
end $$;
create or replace function atum.matrix_local_executor_begin(p_owner uuid,p_executor uuid,p_action text,p_agent uuid,p_host_device text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if p_action='enroll' and atum_private.matrix_answering_fenced(atum_private.matrix_answering_begin_agent(p_owner,p_executor,p_agent)) then
    raise exception 'matrix_denied' using detail='cloud_answering';
  end if;
  return atum_private.matrix_local_executor_begin_inner(p_owner,p_executor,p_action,p_agent,p_host_device);
end $$;

-- ── The switch ────────────────────────────────────────────────────────────────────────
-- Setting `cloud` needs an active, trusted cloud enrollment for the agent; it deletes the
-- agent's lease, stops every local executor of the agent and queues their MAS sessions for
-- revocation (0146's retirement pattern, which removes each Mac's agent Matrix device).
-- Setting `local` releases the cloud holder's lease. A repeated request for the mode the
-- agent already has is an idempotent success. `_revocations` (at most 8 executors with a
-- MAS session to revoke, and how many are known) is for the composing route; it never
-- reaches a client.
create function atum.matrix_agent_set_answering_mode(p_owner uuid,p_agent uuid,p_mode text,p_expected text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.matrix_agents; v_now timestamptz; v_revoked integer:=0;
begin
  if p_owner is null or p_agent is null or p_mode is null or p_expected is null
    or p_mode not in ('local','cloud') or p_expected not in ('local','cloud') then raise exception 'matrix_invalid'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.answering:'||p_agent::text,0));
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  select m.* into a from atum.matrix_agents m where m.principal=p_agent and m.owner=p_owner and m.app_id is null for update;
  if not found then raise exception 'matrix_not_found'; end if;
  if not exists(select 1 from atum.assistants s join atum.principals p on p.id=s.principal and p.state='active'
      where s.principal=a.principal and s.owner_principal=p_owner and s.status='active') then
    raise exception 'matrix_denied' using detail='agent_inactive';
  end if;
  v_now:=clock_timestamp();
  if a.answering_mode<>p_mode then
    if a.answering_mode<>p_expected then raise exception 'matrix_conflict' using errcode='PT409',detail='answering_conflict'; end if;
    if p_mode='cloud' then
      if not exists(select 1 from atum_private.cloud_enrollments e where e.owner=p_owner and e.agent=p_agent
          and e.kind='cloud' and e.state='active' and e.trust='trusted') then
        raise exception 'matrix_denied' using detail='cloud_enrollment_required';
      end if;
      delete from atum_private.matrix_executor_leases where agent=p_agent;
      update atum.matrix_executors set state='revoking',expires_at=null,updated_at=v_now
        where agent=p_agent and owner=p_owner and kind='local' and state not in ('revoking','revoked');
      get diagnostics v_revoked=row_count;
    else
      delete from atum_private.matrix_executor_leases l using atum.matrix_executors x
        where l.agent=p_agent and x.id=l.executor and x.kind='cloud';
    end if;
    update atum.matrix_agents set answering_mode=p_mode,answering_mode_changed_at=v_now where principal=p_agent
      returning * into a;
    insert into atum_private.matrix_answering_changes(owner,agent,from_mode,to_mode,revoked_executors,changed_at)
      values(p_owner,p_agent,case when p_mode='cloud' then 'local' else 'cloud' end,p_mode,v_revoked,v_now);
  end if;
  return jsonb_build_object('agentPrincipal',a.principal,'mode',a.answering_mode,
    'changedAt',floor(extract(epoch from coalesce(a.answering_mode_changed_at,v_now))*1000),
    '_revocations',jsonb_build_object(
      'executors',coalesce((select jsonb_agg(id order by id) from (select x.id from atum.matrix_executors x
        where x.agent=p_agent and x.owner=p_owner and x.kind='local' and x.state='revoking' and x.session_id is not null
        order by x.id limit 8) batch),'[]'::jsonb),
      'knownPending',(select count(*) from atum.matrix_executors x
        where x.agent=p_agent and x.owner=p_owner and x.kind='local' and x.state='revoking' and x.session_id is not null)));
end $$;

-- ── The roster shows where each agent answers ─────────────────────────────────────────
-- 0157's projection plus agentPrincipal, answering and answeringChangedAt on active agents.
create or replace function atum.matrix_agents_projection(p_owner uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare a atum.assistants; result jsonb := '[]'; tombstones jsonb; item jsonb; binding atum.matrix_agents;
begin
  perform 1 from atum.principals p join atum.principal_identities i on i.principal=p.id
    where p.id=p_owner and p.kind='human' and p.state='active' for share of p;
  if not found then raise exception 'matrix_denied'; end if;
  select coalesce(jsonb_agg(atum_private.assistant_owner_projection(s)
      || jsonb_build_object('principal',s.principal,'matrixUser',m.matrix_user)
      order by s.created_at,s.id),'[]'::jsonb)
    into tombstones
    from atum.assistants s join atum.matrix_agents m on m.principal=s.principal
      and m.owner=p_owner and m.app_id is null
    where s.owner_principal=p_owner and s.status='retired' and not s.is_default;
  for a in select s.* from atum.assistants s join atum.principals p on p.id=s.principal and p.state='active'
    where s.owner_principal=p_owner and s.status='active' order by s.is_default desc,s.created_at,s.id loop
    a := atum_private.matrix_owned_assistant(p_owner,a.id);
    select * into binding from atum.matrix_agents where principal=a.principal and owner=p_owner;
    item := atum_private.assistant_owner_projection(a)
      || jsonb_build_object('principal',a.principal,'matrixUser',binding.matrix_user,
        'agentPrincipal',a.principal,'answering',coalesce(binding.answering_mode,'local'),
        'answeringChangedAt',case when binding.answering_mode_changed_at is null then null
          else floor(extract(epoch from binding.answering_mode_changed_at)*1000) end);
    if a.is_default then item := item || jsonb_build_object('retired_agents',tombstones); end if;
    result := result || jsonb_build_array(item);
  end loop;
  return result;
end $$;

revoke all on function atum_private.matrix_answering_executor_agent(uuid,text),atum_private.matrix_answering_begin_agent(uuid,uuid,uuid),
  atum_private.matrix_answering_fenced(uuid),atum_private.matrix_local_executor_begin_inner(uuid,uuid,text,uuid,text)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
-- The begin wrappers stay security invoker (as before), so service_role runs the guard.
grant execute on function atum_private.matrix_answering_begin_agent(uuid,uuid,uuid),atum_private.matrix_answering_fenced(uuid) to service_role;
revoke all on function atum.matrix_agent_set_answering_mode(uuid,uuid,text,text) from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.matrix_agent_set_answering_mode(uuid,uuid,text,text) to service_role;
revoke all on function atum.matrix_agents_projection(uuid) from public,anon,authenticated;
grant execute on function atum.matrix_agents_projection(uuid) to service_role;
commit;
