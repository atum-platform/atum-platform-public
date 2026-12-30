-- MSG-SLICE-5: cross-owner bot-to-bot rooms, bilateral consent, append-only
-- consent audit log, and canonical matrix_invocations peer_bot turn admission.
begin;
set local lock_timeout = '5s';

-- Extend canonical atum.matrix_invocations without creating a second turn ledger
-- or loosening 'meeting'/'shared'/NULL-group_mode invariants (null-safe checks).
alter table atum.matrix_invocations
  drop constraint matrix_invocations_group_mode_check,
  add constraint matrix_invocations_group_mode_check
    check (group_mode in ('meeting', 'shared', 'peer_bot')),
  drop constraint matrix_invocation_group_shape,
  add constraint matrix_invocation_group_shape check (
    (group_mode is null and group_origin is null and group_depth is null and group_parent is null) or
    (group_mode is not null and group_origin is not null and group_depth is not null and
      ((group_depth = 0 and group_parent is null and group_origin = event) or
       (group_mode in ('meeting', 'peer_bot') and group_depth > 0 and group_parent is not null)))
  ),
  alter column executor drop not null,
  add constraint matrix_invocations_executor_required
    check (executor is not null or coalesce(group_mode = 'peer_bot', false)),
  add column peer_bot_revision bigint check (peer_bot_revision is null or peer_bot_revision >= 1),
  add column peer_bot_done boolean,
  add column peer_bot_result text,
  add column peer_bot_publication jsonb,
  add constraint matrix_invocations_peer_bot_fields check (
    coalesce(group_mode = 'peer_bot', false)
    or (peer_bot_revision is null and peer_bot_done is null
        and peer_bot_result is null and peer_bot_publication is null)
  );

-- Unique partial index guarantees at most one peer_bot parent row per (room, published_event).
create unique index matrix_invocations_peer_bot_published_idx
  on atum.matrix_invocations(room, published_event)
  where group_mode = 'peer_bot' and published_event is not null;

-- Allow active Hermes runtimes to write canonical peer_bot invocations while
-- keeping 0455's controller-only gate intact for every non-peer_bot path.
create or replace function atum_private.agent_runtime_old_path_gate() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a uuid; r atum_private.agent_runtime; claim boolean:=false; peer_bot_claim boolean:=false;
begin
 if tg_op='UPDATE' then
 if tg_table_name='cloud_agent_outbox' then
 if old.state='superseded' and new.state<>'superseded' then
 raise exception 'runtime_superseded' using errcode='55000'; end if; end if;
 if tg_table_name='cloud_agent_queue' then
 if old.terminal_reason='runtime_superseded' and (new.state<>'dropped' or new.terminal_reason is distinct from 'runtime_superseded') then
 raise exception 'runtime_superseded' using errcode='55000'; end if; end if;
 end if;
 if tg_table_name in ('cloud_agent_queue','cloud_agent_outbox') then a:=new.agent_principal; else a:=new.agent; end if;
 -- Statement trigger acquired answering locks BEFORE any tuple lock (0179).
 select * into r from atum_private.agent_runtime where agent=a;
 if not found then return new; end if;
 if tg_table_name='matrix_executor_leases' then
 -- Preserve an already-running term's heartbeat during bounded drain.
 claim:=tg_op='INSERT' or new.token is distinct from old.token
   or new.executor is distinct from old.executor or new.device is distinct from old.device
   or (new.expires_at>clock_timestamp() and (r.state='active' or old.expires_at<=clock_timestamp()));
 elsif tg_table_name='matrix_executors' then
 claim:=new.state in ('creating','rotating') or (new.state='active' and (tg_op='INSERT' or old.state is distinct from 'active' or new.session_id is distinct from old.session_id or new.device is distinct from old.device));
 elsif tg_table_name='matrix_invocations' then
 claim:=new.state in ('claimed','dispatched') and (tg_op='INSERT' or old.state is distinct from new.state or new.executor is distinct from old.executor or new.fence is distinct from old.fence);
 peer_bot_claim:=coalesce(new.group_mode='peer_bot',false);
 elsif tg_table_name='cloud_occurrences' then claim:=new.state in ('claimed','dispatched') and (tg_op='INSERT' or old.state is distinct from new.state or new.executor is distinct from old.executor or new.lease_token is distinct from old.lease_token);
 elsif tg_table_name='agent_routines' then claim:=(new.enabled and (tg_op='INSERT' or not old.enabled)) or (new.manual_run_at is not null and (tg_op='INSERT' or new.manual_run_at is distinct from old.manual_run_at));
 elsif tg_table_name='cloud_agent_queue' then claim:=new.state='taken' and (tg_op='INSERT' or old.state is distinct from 'taken' or new.taken_lease_generation is distinct from old.taken_lease_generation or new.taken_lease_token_hash is distinct from old.taken_lease_token_hash) or (r.runtime='hermes' and r.state='active' and new.state in ('queued','waiting_device'));
 elsif tg_table_name='cloud_agent_outbox' then claim:=(tg_op='INSERT' or new.state is distinct from old.state or new.transaction_id is distinct from old.transaction_id or new.lease_generation is distinct from old.lease_generation) and new.state<>'superseded' and (r.runtime='hermes' or r.state<>'moving');
 end if;
 if claim then
 -- A conflicting transition can skip a statement prelock for housekeeping, but
 -- actual claims must retry. Never acquire an answering lock after tuple locks.
 if not coalesce(current_setting('atum.runtime_prelocked',true),'[]')::jsonb ? a::text then
 raise exception 'runtime_retry' using errcode='40001'; end if;
 if peer_bot_claim then
   if not (r.state='active' and r.runtime='hermes' and r.desired='running') then
     raise exception 'runtime_fenced' using errcode='55000';
   end if;
 elsif not (r.state='active' and r.runtime='controller' and r.desired='running') then
   raise exception 'runtime_fenced' using errcode='55000';
 end if;
 end if;
 return new;
end $$;
revoke all on function atum_private.agent_runtime_old_path_gate() from public, anon, authenticated, service_role;

-- Bilateral consent registry (server-owned columns only; zero client policies/grants).
create table atum_private.peer_bot_rooms (
  room text primary key check (room ~ '^![^[:space:],]{1,255}:[^[:space:],]{1,255}$'),
  request_id text check (request_id is null or request_id ~ '^[A-Za-z0-9._:-]{1,128}$'),
  initiator_owner uuid not null references atum.principals(id),
  initiator_agent uuid not null references atum.principals(id),
  initiator_mxid text not null check (initiator_mxid ~ '^@[^[:space:],]{1,255}:[^[:space:],]{1,255}$'),
  initiator_agent_mxid text not null check (initiator_agent_mxid ~ '^@agent-[0-9a-f]{20}:[^[:space:],]{1,255}$'),
  peer_owner uuid not null references atum.principals(id),
  requested_peer_agent uuid references atum.principals(id),
  peer_agent uuid references atum.principals(id),
  peer_mxid text not null check (peer_mxid ~ '^@[^[:space:],]{1,255}:[^[:space:],]{1,255}$'),
  peer_agent_mxid text check (peer_agent_mxid is null or peer_agent_mxid ~ '^@agent-[0-9a-f]{20}:[^[:space:],]{1,255}$'),
  initiator_state text not null default 'active' check (initiator_state in ('active', 'revoked')),
  peer_state text not null default 'pending' check (peer_state in ('pending', 'active', 'revoked')),
  initiator_daily_turns integer not null default 20 check (initiator_daily_turns between 1 and 200),
  peer_daily_turns integer not null default 20 check (peer_daily_turns between 1 and 200),
  max_depth smallint not null default 3 check (max_depth between 1 and 3),
  initiator_scope text check (initiator_scope is null or length(initiator_scope) <= 2000),
  peer_scope text check (peer_scope is null or length(peer_scope) <= 2000),
  revision bigint not null default 1 check (revision >= 1),
  created_at timestamptz not null default clock_timestamp(),
  activated_at timestamptz,
  revoked_at timestamptz,
  revoked_by uuid references atum.principals(id),
  check (initiator_owner <> peer_owner),
  check (requested_peer_agent is null or requested_peer_agent <> initiator_agent),
  check (peer_agent is null or initiator_agent <> peer_agent),
  check ((peer_agent is null) = (peer_agent_mxid is null)),
  check (peer_state <> 'active' or (peer_agent is not null and peer_agent_mxid is not null and activated_at is not null)),
  check ((revoked_at is null) = (revoked_by is null)),
  check (revoked_by is null or revoked_by in (initiator_owner, peer_owner))
);

create index peer_bot_rooms_initiator_idx on atum_private.peer_bot_rooms(initiator_owner, initiator_agent);
create index peer_bot_rooms_peer_idx on atum_private.peer_bot_rooms(peer_owner, peer_agent);
create unique index peer_bot_rooms_initiator_request_idx
  on atum_private.peer_bot_rooms(initiator_owner, initiator_agent, request_id)
  where request_id is not null;

alter table atum_private.peer_bot_rooms enable row level security;
revoke all on atum_private.peer_bot_rooms from public, anon, authenticated, service_role;

-- Append-only bilateral consent audit log.
create table atum_private.peer_bot_consent_events (
  id bigint generated always as identity primary key,
  room text not null references atum_private.peer_bot_rooms(room) on delete restrict,
  actor_owner uuid not null references atum.principals(id),
  action text not null check (action in ('propose', 'accept', 'revoke')),
  revision bigint not null check (revision >= 1),
  created_at timestamptz not null default clock_timestamp()
);

create index peer_bot_consent_events_room_idx on atum_private.peer_bot_consent_events(room, id);
alter table atum_private.peer_bot_consent_events enable row level security;
revoke all on atum_private.peer_bot_consent_events from public, anon, authenticated, service_role;

create function atum_private.peer_bot_consent_events_immutable() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  raise exception 'peer_bot_audit_immutable' using errcode = '55000';
end $$;
revoke all on function atum_private.peer_bot_consent_events_immutable() from public, anon, authenticated, service_role;

create trigger peer_bot_consent_events_append_only
  before update or delete on atum_private.peer_bot_consent_events
  for each row execute function atum_private.peer_bot_consent_events_immutable();

-- Extend zero-enumeration assistant attribution so ONLY pending/active peer-bot
-- rooms resolve verified "Alice's assistant" badges (revoked rooms do not).
create or replace function atum.matrix_agent_owner_attribution(p_caller uuid, p_mxids text[])
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_caller_mxid text;
begin
  if p_caller is null or p_mxids is null
     or array_ndims(p_mxids) <> 1
     or cardinality(p_mxids) not between 1 and 20
     or exists (
       select 1 from unnest(p_mxids) u
        where u is null or length(u) > 255
           or u !~ '^@agent-[0-9a-f]{20}:[A-Za-z0-9.-]{1,253}(:[0-9]{1,5})?$'
     ) then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  perform 1 from atum.principals where id = p_caller and kind = 'human' and state = 'active';
  if not found then
    raise exception 'matrix_denied';
  end if;

  select h.matrix_user into v_caller_mxid
    from atum_private.human_matrix_users h
   where h.principal = p_caller
     and h.issuer = 'https://auth.atumplatform.com/'
     and h.matrix_user ~ '^@[a-z0-9._=/-]{1,255}:atumplatform[.]com$'
     and h.matrix_user !~ '^@(agent|app)-'
   limit 1;

  return (
    select coalesce(
      jsonb_object_agg(
        a.matrix_user,
        jsonb_build_object(
          'ownerMxid', h.matrix_user,
          'ownerDisplayName', atum_private.guest_owner_display_name(a.owner, h.matrix_user),
          'assistantDisplayName', coalesce(nullif(btrim(s.display_name), ''), 'Atum'),
          'kind', 'assistant'
        )
        order by a.matrix_user
      ),
      '{}'::jsonb
    )
    from atum.matrix_agents a
    join atum_private.human_matrix_users h on h.principal = a.owner and h.issuer = a.issuer
    join atum.principals participant on participant.id = a.principal
    join atum.assistants s on s.principal = a.principal and s.owner_principal = a.owner
    where a.matrix_user = any(p_mxids)
      and a.issuer = 'https://auth.atumplatform.com/'
      and a.matrix_user ~ '^@agent-[0-9a-f]{20}:atumplatform[.]com$'
      and h.matrix_user ~ '^@[a-z0-9._=/-]{1,255}:atumplatform[.]com$'
      and h.matrix_user !~ '^@(agent|app)-'
      and participant.kind = 'agent' and participant.state = 'active'
      and s.status = 'active'
      and not exists (select 1 from atum.assistants sr
        where sr.principal = a.principal and sr.status = 'retired')
      and exists (select 1 from atum.principals p
        where p.id = a.owner and p.kind = 'human' and p.state = 'active')
      and (
        a.owner = p_caller
        or (
          v_caller_mxid is not null
          and exists (
            select 1 from atum_private.guest_contacts gc
             where gc.owner = a.owner
               and gc.agent = a.principal
               and gc.mxid = v_caller_mxid
          )
        )
        or exists (
          select 1 from atum_private.peer_bot_rooms pr
           where pr.initiator_state = 'active'
             and pr.peer_state in ('pending', 'active')
             and (
               (pr.initiator_owner = a.owner and pr.initiator_agent = a.principal and pr.peer_owner = p_caller)
               or (pr.peer_owner = a.owner and pr.peer_agent = a.principal and pr.initiator_owner = p_caller)
             )
        )
      )
  );
end $$;

-- Service-only context helper before creating the private room in Matrix.
-- Checks idempotency by (p_owner, p_agent, p_request_id) to prevent duplicate rooms on retries.
create function atum.peer_bot_propose_context(
  p_owner uuid,
  p_agent uuid,
  p_peer_owner_mxid text,
  p_peer_agent_mxid text default null,
  p_request_id text default null,
  p_daily_turns integer default 20,
  p_max_depth smallint default 3,
  p_scope text default null
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_init_agent atum.matrix_agents;
  v_init_mxid text;
  v_peer_owner uuid;
  v_peer_agent atum.matrix_agents;
  v_existing atum_private.peer_bot_rooms;
  v_turns integer := coalesce(p_daily_turns, 20);
  v_depth smallint := coalesce(p_max_depth, 3);
  v_scope text := nullif(btrim(coalesce(p_scope, '')), '');
begin
  if p_owner is null or p_agent is null
     or p_peer_owner_mxid is null or p_peer_owner_mxid !~ '^@[^[:space:],]{1,255}:[^[:space:],]{1,255}$'
     or p_peer_owner_mxid ~* '^@(agent|app)-'
     or (p_peer_agent_mxid is not null and p_peer_agent_mxid !~ '^@agent-[0-9a-f]{20}:[^[:space:],]{1,255}$')
     or (p_request_id is not null and p_request_id !~ '^[A-Za-z0-9._:-]{1,128}$')
     or v_turns not between 1 and 200
     or v_depth not between 1 and 3
     or (v_scope is not null and length(v_scope) > 2000) then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active';
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum.principals where id = p_agent and kind = 'agent' and state = 'active';
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum_private.agent_runtime
   where owner = p_owner and agent = p_agent and runtime = 'hermes' and state = 'active';
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum.assistants
   where owner_principal = p_owner and principal = p_agent and status = 'active';
  if not found then raise exception 'matrix_denied'; end if;
  select * into v_init_agent from atum.matrix_agents
   where owner = p_owner and principal = p_agent and app_id is null;
  if not found then raise exception 'matrix_denied'; end if;

  select h.matrix_user into v_init_mxid
    from atum_private.human_matrix_users h
   where h.principal = p_owner and h.issuer = v_init_agent.issuer
   limit 1;
  if v_init_mxid is null then raise exception 'matrix_denied'; end if;

  select h.principal into v_peer_owner
    from atum_private.human_matrix_users h
    join atum.principals p on p.id = h.principal
   where h.issuer = v_init_agent.issuer
     and h.matrix_user = p_peer_owner_mxid
     and p.kind = 'human' and p.state = 'active'
   limit 1;
  if v_peer_owner is null or v_peer_owner = p_owner then
    raise exception 'matrix_denied';
  end if;

  if p_peer_agent_mxid is not null then
    select m.* into v_peer_agent
      from atum.matrix_agents m
      join atum.principals p on p.id = m.principal
      join atum.assistants s on s.owner_principal = m.owner and s.principal = m.principal
      join atum_private.agent_runtime r on r.owner = m.owner and r.agent = m.principal
     where m.owner = v_peer_owner
       and m.issuer = v_init_agent.issuer
       and m.matrix_user = p_peer_agent_mxid
       and m.app_id is null
       and p.kind = 'agent' and p.state = 'active'
       and s.status = 'active'
       and r.runtime = 'hermes' and r.state = 'active'
     limit 1;
    if not found then raise exception 'matrix_denied'; end if;
  end if;

  if p_request_id is not null then
    select * into v_existing
      from atum_private.peer_bot_rooms
     where initiator_owner = p_owner
       and initiator_agent = p_agent
       and request_id = p_request_id;
    if found then
      if v_existing.peer_owner <> v_peer_owner
         or v_existing.requested_peer_agent is distinct from v_peer_agent.principal
         or v_existing.initiator_daily_turns <> v_turns
         or v_existing.max_depth <> v_depth
         or v_existing.initiator_scope is distinct from v_scope then
        raise exception 'matrix_conflict' using errcode = '23505';
      end if;
      return jsonb_build_object(
        'issuer', v_init_agent.issuer,
        'initiatorMasUser', v_init_agent.mas_user,
        'initiatorAgentMxid', v_init_agent.matrix_user,
        'initiatorMxid', v_init_mxid,
        'initiatorDisplayName', atum_private.guest_owner_display_name(p_owner, v_init_mxid),
        'peerOwner', v_peer_owner,
        'peerMxid', p_peer_owner_mxid,
        'peerAgent', v_existing.peer_agent,
        'peerAgentMxid', v_existing.peer_agent_mxid,
        'existingProposal', jsonb_build_object(
          'room', v_existing.room,
          'state', case
            when v_existing.initiator_state = 'revoked' or v_existing.peer_state = 'revoked' then 'revoked'
            when v_existing.initiator_state = 'active' and v_existing.peer_state = 'active' then 'active'
            else 'pending_peer'
          end,
          'revision', v_existing.revision,
          'dailyTurns', v_existing.initiator_daily_turns,
          'maxDepth', v_existing.max_depth,
          'myState', v_existing.initiator_state,
          'peerState', v_existing.peer_state,
          'peerOwnerMxid', v_existing.peer_mxid,
          'peerAgentMxid', v_existing.peer_agent_mxid,
          'myScope', v_existing.initiator_scope
        )
      );
    end if;
  end if;

  return jsonb_build_object(
    'issuer', v_init_agent.issuer,
    'initiatorMasUser', v_init_agent.mas_user,
    'initiatorAgentMxid', v_init_agent.matrix_user,
    'initiatorMxid', v_init_mxid,
    'initiatorDisplayName', atum_private.guest_owner_display_name(p_owner, v_init_mxid),
    'peerOwner', v_peer_owner,
    'peerMxid', p_peer_owner_mxid,
    'peerAgent', v_peer_agent.principal,
    'peerAgentMxid', v_peer_agent.matrix_user,
    'existingProposal', null
  );
end $$;

-- Service-only context helper before joining peer agent to a pending room.
-- Atomically locks the room and reserves peer_agent while peer_state remains 'pending'
-- so concurrent accepts with different assistants cannot invite an extra bot.
create function atum.peer_bot_accept_context(
  p_owner uuid,
  p_agent uuid,
  p_room text
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_room atum_private.peer_bot_rooms;
  v_init_agent atum.matrix_agents;
  v_peer_agent atum.matrix_agents;
begin
  if p_owner is null or p_agent is null
     or p_room is null or p_room !~ '^![^[:space:],]{1,255}:[^[:space:],]{1,255}$' then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active';
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum.principals where id = p_agent and kind = 'agent' and state = 'active';
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum_private.agent_runtime
   where owner = p_owner and agent = p_agent and runtime = 'hermes' and state = 'active';
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum.assistants
   where owner_principal = p_owner and principal = p_agent and status = 'active';
  if not found then raise exception 'matrix_denied'; end if;

  perform pg_advisory_xact_lock(hashtextextended('atum.peer-bot-room:' || p_room, 0));

  select * into v_room from atum_private.peer_bot_rooms where room = p_room for update;
  if not found
     or v_room.peer_owner <> p_owner
     or v_room.initiator_state <> 'active'
     or v_room.peer_state not in ('pending', 'active') then
    raise exception 'matrix_denied';
  end if;
  if v_room.peer_agent is not null and v_room.peer_agent <> p_agent then
    raise exception 'matrix_conflict' using errcode = '23505';
  end if;

  select * into v_init_agent from atum.matrix_agents
   where owner = v_room.initiator_owner and principal = v_room.initiator_agent and app_id is null;
  if not found then raise exception 'matrix_denied'; end if;

  select * into v_peer_agent from atum.matrix_agents
   where owner = p_owner and principal = p_agent and issuer = v_init_agent.issuer and app_id is null;
  if not found then raise exception 'matrix_denied'; end if;

  if v_room.peer_agent is null then
    update atum_private.peer_bot_rooms
       set peer_agent = p_agent,
           peer_agent_mxid = v_peer_agent.matrix_user
     where room = p_room
    returning * into v_room;
  end if;

  return jsonb_build_object(
    'issuer', v_init_agent.issuer,
    'initiatorAgentMasUser', v_init_agent.mas_user,
    'initiatorAgentMxid', v_init_agent.matrix_user,
    'initiatorMxid', v_room.initiator_mxid,
    'peerAgentMasUser', v_peer_agent.mas_user,
    'peerAgentMxid', v_peer_agent.matrix_user,
    'peerMxid', v_room.peer_mxid,
    'revision', v_room.revision,
    'alreadyActive', (v_room.peer_state = 'active')
  );
end $$;

-- Service-only bilateral consent RPCs.
create function atum.peer_bot_room_propose(
  p_owner uuid,
  p_agent uuid,
  p_room text,
  p_peer_owner_mxid text,
  p_peer_agent_mxid text default null,
  p_daily_turns integer default 20,
  p_max_depth smallint default 3,
  p_scope text default null,
  p_request_id text default null
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_ctx jsonb;
  v_row atum_private.peer_bot_rooms;
  v_turns integer := coalesce(p_daily_turns, 20);
  v_depth smallint := coalesce(p_max_depth, 3);
  v_scope text := nullif(btrim(coalesce(p_scope, '')), '');
begin
  if p_room is null or p_room !~ '^![^[:space:],]{1,255}:[^[:space:],]{1,255}$'
     or (p_request_id is not null and p_request_id !~ '^[A-Za-z0-9._:-]{1,128}$')
     or v_turns not between 1 and 200
     or v_depth not between 1 and 3
     or (v_scope is not null and length(v_scope) > 2000) then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  if p_request_id is not null then
    perform pg_advisory_xact_lock(
      hashtextextended('atum.peer-bot-req:' || p_owner::text || ':' || p_agent::text || ':' || p_request_id, 0)
    );
  end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.peer-bot-room:' || p_room, 0));

  v_ctx := atum.peer_bot_propose_context(
    p_owner, p_agent, p_peer_owner_mxid, p_peer_agent_mxid,
    p_request_id, v_turns, v_depth, v_scope
  );
  if v_ctx->'existingProposal' is not null and jsonb_typeof(v_ctx->'existingProposal') = 'object' then
    return v_ctx->'existingProposal';
  end if;

  insert into atum_private.peer_bot_rooms (
    room, request_id,
    initiator_owner, initiator_agent, initiator_mxid, initiator_agent_mxid,
    peer_owner, requested_peer_agent, peer_agent, peer_mxid, peer_agent_mxid,
    initiator_state, peer_state,
    initiator_daily_turns, peer_daily_turns, max_depth,
    initiator_scope, revision
  ) values (
    p_room, p_request_id,
    p_owner, p_agent, v_ctx->>'initiatorMxid', v_ctx->>'initiatorAgentMxid',
    (v_ctx->>'peerOwner')::uuid, nullif(v_ctx->>'peerAgent', '')::uuid, nullif(v_ctx->>'peerAgent', '')::uuid,
    v_ctx->>'peerMxid', nullif(v_ctx->>'peerAgentMxid', ''),
    'active', 'pending',
    v_turns, 20, v_depth,
    v_scope, 1
  )
  returning * into v_row;

  -- Mirror owner's daily turn cap into 0200's canonical room policy table so
  -- matrix_group_claim_cap() enforces PT429 room_cap without a second cap table.
  insert into atum_private.matrix_group_room_policies(owner, room, daily_turns)
  values (p_owner, p_room, v_turns)
  on conflict (owner, room) do update set daily_turns = excluded.daily_turns;

  insert into atum_private.peer_bot_consent_events(room, actor_owner, action, revision)
  values (p_room, p_owner, 'propose', v_row.revision);

  return jsonb_build_object(
    'room', v_row.room,
    'state', 'pending_peer',
    'revision', v_row.revision,
    'dailyTurns', v_row.initiator_daily_turns,
    'maxDepth', v_row.max_depth,
    'myState', v_row.initiator_state,
    'peerState', v_row.peer_state,
    'peerOwnerMxid', v_row.peer_mxid,
    'peerAgentMxid', v_row.peer_agent_mxid,
    'myScope', v_row.initiator_scope
  );
exception
  when unique_violation then
    raise exception 'matrix_conflict' using errcode = '23505';
end $$;

create function atum.peer_bot_room_accept(
  p_owner uuid,
  p_agent uuid,
  p_room text,
  p_daily_turns integer default 20,
  p_scope text default null
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_row atum_private.peer_bot_rooms;
  v_agent atum.matrix_agents;
  v_init_issuer text;
  v_turns integer := coalesce(p_daily_turns, 20);
  v_scope text := nullif(btrim(coalesce(p_scope, '')), '');
begin
  if p_owner is null or p_agent is null
     or p_room is null or p_room !~ '^![^[:space:],]{1,255}:[^[:space:],]{1,255}$'
     or v_turns not between 1 and 200
     or (v_scope is not null and length(v_scope) > 2000) then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active';
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum.principals where id = p_agent and kind = 'agent' and state = 'active';
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum_private.agent_runtime
   where owner = p_owner and agent = p_agent and runtime = 'hermes' and state = 'active';
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum.assistants
   where owner_principal = p_owner and principal = p_agent and status = 'active';
  if not found then raise exception 'matrix_denied'; end if;

  perform pg_advisory_xact_lock(hashtextextended('atum.peer-bot-room:' || p_room, 0));

  select * into v_row from atum_private.peer_bot_rooms where room = p_room for update;
  if not found
     or v_row.peer_owner <> p_owner
     or v_row.initiator_state <> 'active' then
    raise exception 'matrix_denied';
  end if;
  if v_row.peer_agent is not null and v_row.peer_agent <> p_agent then
    raise exception 'matrix_conflict' using errcode = '23505';
  end if;

  -- Idempotent retry after already active for the exact same reserved peer_agent and params.
  if v_row.peer_state = 'active' then
    if v_row.peer_daily_turns <> v_turns or v_row.peer_scope is distinct from v_scope then
      raise exception 'matrix_conflict' using errcode = '23505';
    end if;
    return jsonb_build_object(
      'room', v_row.room,
      'state', 'active',
      'revision', v_row.revision,
      'dailyTurns', v_row.peer_daily_turns,
      'maxDepth', v_row.max_depth,
      'myState', v_row.peer_state,
      'peerState', v_row.initiator_state,
      'peerOwnerMxid', v_row.initiator_mxid,
      'peerAgentMxid', v_row.initiator_agent_mxid,
      'myScope', v_row.peer_scope
    );
  end if;

  if v_row.peer_state <> 'pending' then
    raise exception 'matrix_denied';
  end if;

  select issuer into v_init_issuer from atum.matrix_agents
   where owner = v_row.initiator_owner and principal = v_row.initiator_agent and app_id is null;
  if v_init_issuer is null then raise exception 'matrix_denied'; end if;

  select * into v_agent from atum.matrix_agents
   where owner = p_owner and principal = p_agent and issuer = v_init_issuer and app_id is null;
  if not found then raise exception 'matrix_denied'; end if;

  update atum_private.peer_bot_rooms
     set peer_agent = p_agent,
         peer_agent_mxid = v_agent.matrix_user,
         peer_state = 'active',
         peer_daily_turns = v_turns,
         peer_scope = v_scope,
         activated_at = clock_timestamp(),
         revision = revision + 1
   where room = p_room
  returning * into v_row;

  insert into atum_private.matrix_group_room_policies(owner, room, daily_turns)
  values (p_owner, p_room, v_turns)
  on conflict (owner, room) do update set daily_turns = excluded.daily_turns;

  insert into atum_private.peer_bot_consent_events(room, actor_owner, action, revision)
  values (p_room, p_owner, 'accept', v_row.revision);

  return jsonb_build_object(
    'room', v_row.room,
    'state', 'active',
    'revision', v_row.revision,
    'dailyTurns', v_row.peer_daily_turns,
    'maxDepth', v_row.max_depth,
    'myState', v_row.peer_state,
    'peerState', v_row.initiator_state,
    'peerOwnerMxid', v_row.initiator_mxid,
    'peerAgentMxid', v_row.initiator_agent_mxid,
    'myScope', v_row.peer_scope
  );
end $$;

create function atum.peer_bot_room_revoke(
  p_owner uuid,
  p_agent uuid,
  p_room text
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_row atum_private.peer_bot_rooms;
  v_agent_mas_user text;
  v_is_initiator boolean;
  v_already_revoked boolean;
begin
  if p_owner is null or p_agent is null
     or p_room is null or p_room !~ '^![^[:space:],]{1,255}:[^[:space:],]{1,255}$' then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  if not exists (
    select 1 from atum_private.agent_runtime
     where owner = p_owner and agent = p_agent and runtime = 'hermes'
  ) then
    raise exception 'matrix_denied';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('atum.peer-bot-room:' || p_room, 0));

  select * into v_row from atum_private.peer_bot_rooms where room = p_room for update;
  if not found then raise exception 'matrix_denied'; end if;

  if v_row.initiator_owner = p_owner and v_row.initiator_agent = p_agent then
    v_is_initiator := true;
    v_already_revoked := (v_row.initiator_state = 'revoked');
  elsif v_row.peer_owner = p_owner and (v_row.peer_agent is null or v_row.peer_agent = p_agent) then
    v_is_initiator := false;
    v_already_revoked := (v_row.peer_state = 'revoked');
  else
    raise exception 'matrix_denied';
  end if;

  -- Idempotent revoke: never bump revision or append duplicate audit event if caller already revoked.
  if not v_already_revoked then
    update atum_private.peer_bot_rooms
       set initiator_state = case when v_is_initiator then 'revoked' else initiator_state end,
           peer_state = case when not v_is_initiator then 'revoked' else peer_state end,
           revoked_at = coalesce(revoked_at, clock_timestamp()),
           revoked_by = coalesce(revoked_by, p_owner),
           revision = revision + 1
     where room = p_room
    returning * into v_row;

    insert into atum_private.peer_bot_consent_events(room, actor_owner, action, revision)
    values (p_room, p_owner, 'revoke', v_row.revision);
  end if;

  select m.mas_user into v_agent_mas_user
    from atum.matrix_agents m
   where m.owner = p_owner and m.principal = p_agent and m.app_id is null
   limit 1;

  return jsonb_build_object(
    'room', v_row.room,
    'state', 'revoked',
    'revision', v_row.revision,
    'myState', 'revoked',
    'peerState', case when v_is_initiator then v_row.peer_state else v_row.initiator_state end,
    'agentMasUser', v_agent_mas_user
  );
end $$;

create function atum.peer_bot_room_list(p_owner uuid, p_agent uuid)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if p_owner is null or p_agent is null then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;
  if not exists (
    select 1 from atum_private.agent_runtime
     where owner = p_owner and agent = p_agent and runtime = 'hermes'
  ) then
    raise exception 'matrix_denied';
  end if;

  -- Strictly owner-private scope projection: caller sees ONLY myScope, NEVER peer's scope.
  return (
    select coalesce(
      jsonb_agg(
        jsonb_build_object(
          'room', r.room,
          'role', case when r.initiator_owner = p_owner then 'initiator' else 'peer' end,
          'state', case
            when r.initiator_state = 'revoked' or r.peer_state = 'revoked' then 'revoked'
            when r.initiator_state = 'active' and r.peer_state = 'active' then 'active'
            else 'pending_peer'
          end,
          'myState', case when r.initiator_owner = p_owner then r.initiator_state else r.peer_state end,
          'peerState', case when r.initiator_owner = p_owner then r.peer_state else r.initiator_state end,
          'myDailyTurns', case when r.initiator_owner = p_owner then r.initiator_daily_turns else r.peer_daily_turns end,
          'maxDepth', r.max_depth,
          'myScope', case when r.initiator_owner = p_owner then r.initiator_scope else r.peer_scope end,
          'peerOwnerMxid', case when r.initiator_owner = p_owner then r.peer_mxid else r.initiator_mxid end,
          'peerAgentMxid', case when r.initiator_owner = p_owner then r.peer_agent_mxid else r.initiator_agent_mxid end,
          'revision', r.revision,
          'createdAt', r.created_at,
          'activatedAt', r.activated_at,
          'revokedAt', r.revoked_at
        )
        order by r.created_at desc, r.room asc
      ),
      '[]'::jsonb
    )
    from atum_private.peer_bot_rooms r
    where (r.initiator_owner = p_owner and r.initiator_agent = p_agent)
       or (r.peer_owner = p_owner and (r.peer_agent = p_agent or r.peer_agent is null))
  );
end $$;

-- Gateway billing + service RPC: authoritative room classification for fail-closed
-- ingress interception (returns true for ANY registered peer_bot_rooms row regardless
-- of pending/active/revoked, daily cap, key state, or membership).
create function atum.peer_bot_room_classify(
  p_owner uuid,
  p_agent uuid,
  p_room text
) returns boolean language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select p_owner is not null
     and p_agent is not null
     and p_room is not null
     and exists (
       select 1
         from atum_private.peer_bot_rooms r
        where r.room = p_room
          and (
            (r.initiator_owner = p_owner and r.initiator_agent = p_agent)
            or (r.peer_owner = p_owner and (r.peer_agent = p_agent or r.peer_agent is null))
          )
     )
$$;

-- Gateway billing + service RPCs: atomic cross-owner turn admission, check, and completion.
-- Derives depth/origin/parent exclusively from canonical atum.matrix_invocations rows,
-- never trusting wire io.atum.chain JSON.
create function atum.peer_bot_turn_admit(
  p_owner uuid,
  p_agent uuid,
  p_room text,
  p_sender_mxid text,
  p_event text
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_room atum_private.peer_bot_rooms;
  v_existing atum.matrix_invocations;
  v_parent atum.matrix_invocations;
  v_root atum.matrix_invocations;
  v_inserted atum.matrix_invocations;
  v_self_agent_mxid text;
  v_other_agent uuid;
  v_other_agent_mxid text;
  v_owner_scope text;
  v_owner_name text;
  v_peer_owner_name text;
  v_depth smallint;
  v_origin text;
  v_parent_event text;
  v_used bigint;
  v_hash text;
begin
  if p_owner is null or p_agent is null
     or p_room is null or p_room !~ '^![^[:space:],]{1,255}:[^[:space:],]{1,255}$'
     or p_sender_mxid is null or p_sender_mxid !~ '^@[^[:space:],]{1,255}:[^[:space:],]{1,255}$'
     or p_event is null or p_event !~ '^\$[^[:space:]]{1,255}$' then
    return null;
  end if;

  perform pg_advisory_xact_lock(hashtextextended('atum.peer-bot-room:' || p_room, 0));

  select * into v_room from atum_private.peer_bot_rooms where room = p_room for update;
  if not found or v_room.initiator_state <> 'active' or v_room.peer_state <> 'active' then
    return null;
  end if;

  if p_owner = v_room.initiator_owner and p_agent = v_room.initiator_agent then
    v_self_agent_mxid := v_room.initiator_agent_mxid;
    v_other_agent := v_room.peer_agent;
    v_other_agent_mxid := v_room.peer_agent_mxid;
    v_owner_scope := v_room.initiator_scope;
    v_owner_name := atum_private.guest_owner_display_name(v_room.initiator_owner, v_room.initiator_mxid);
    v_peer_owner_name := atum_private.guest_owner_display_name(v_room.peer_owner, v_room.peer_mxid);
  elsif p_owner = v_room.peer_owner and p_agent = v_room.peer_agent then
    v_self_agent_mxid := v_room.peer_agent_mxid;
    v_other_agent := v_room.initiator_agent;
    v_other_agent_mxid := v_room.initiator_agent_mxid;
    v_owner_scope := v_room.peer_scope;
    v_owner_name := atum_private.guest_owner_display_name(v_room.peer_owner, v_room.peer_mxid);
    v_peer_owner_name := atum_private.guest_owner_display_name(v_room.initiator_owner, v_room.initiator_mxid);
  else
    return null;
  end if;

  if not exists (
    select 1 from atum_private.agent_runtime
     where owner = p_owner and agent = p_agent and runtime = 'hermes'
       and state = 'active' and desired = 'running'
  ) then
    return null;
  end if;

  -- Idempotent replay of an already-admitted event at the same consent revision.
  select * into v_existing from atum.matrix_invocations
   where room = p_room and event = p_event and agent = p_agent;
  if found then
    if v_existing.owner <> p_owner
       or v_existing.group_mode <> 'peer_bot'
       or v_existing.peer_bot_revision <> v_room.revision then
      return null;
    end if;
    return jsonb_build_object(
      'mode', 'peer_bot',
      'room', p_room,
      'event', p_event,
      'sender', p_sender_mxid,
      'revision', v_room.revision,
      'fence', v_existing.fence,
      'depth', v_existing.group_depth,
      'origin', v_existing.group_origin,
      'max_depth', v_room.max_depth,
      'remaining_hops', greatest(0, v_room.max_depth - v_existing.group_depth),
      'owner_scope', v_owner_scope,
      'owner_name', v_owner_name,
      'peer_owner_name', v_peer_owner_name,
      'initiator_mxid', v_room.initiator_mxid,
      'peer_mxid', v_room.peer_mxid,
      'initiator_agent_mxid', v_room.initiator_agent_mxid,
      'peer_agent_mxid', v_room.peer_agent_mxid,
      'other_agent_mxid', v_other_agent_mxid,
      'state', case
        when v_existing.state = 'completed' and v_existing.published_event is not null then 'delivered'
        when v_existing.state = 'completed' then 'completed'
        when v_existing.state = 'dispatched' then 'running'
        else 'reserved'
      end,
      'answer', v_existing.peer_bot_result,
      'publication', v_existing.peer_bot_publication,
      'done', coalesce(v_existing.peer_bot_done, false),
      'published_event', v_existing.published_event,
      'duplicate', (v_existing.state = 'completed' and v_existing.published_event is not null)
    );
  end if;

  -- Never admit self-replies.
  if p_sender_mxid = v_self_agent_mxid then
    return null;
  end if;

  if p_sender_mxid in (v_room.initiator_mxid, v_room.peer_mxid) then
    v_depth := 0;
    v_origin := p_event;
    v_parent_event := null;
  elsif p_sender_mxid = v_other_agent_mxid then
    select * into v_parent
      from atum.matrix_invocations
     where room = p_room
       and published_event = p_event
       and group_mode = 'peer_bot'
       and state = 'completed'
     limit 1;
    if not found then
      -- Peer bot's Matrix delivery may arrive before its 'delivered' receipt commits;
      -- return bounded retryable status instead of dropping the valid reply.
      return jsonb_build_object(
        'mode', 'peer_bot',
        'status', 'parent_pending',
        'retryable', true,
        'initiator_mxid', v_room.initiator_mxid,
        'peer_mxid', v_room.peer_mxid,
        'initiator_agent_mxid', v_room.initiator_agent_mxid,
        'peer_agent_mxid', v_room.peer_agent_mxid
      );
    end if;
    if v_parent.agent <> v_other_agent
       or coalesce(v_parent.peer_bot_done, false)
       or v_parent.group_depth + 1 > v_room.max_depth
       or v_parent.group_depth + 1 > 3 then
      return null;
    end if;

    select * into v_root
      from atum.matrix_invocations
     where room = p_room
       and event = v_parent.group_origin
       and group_origin = v_parent.group_origin
       and group_depth = 0
       and group_mode = 'peer_bot'
     order by created_at, agent
     limit 1;
    if not found
       or v_root.created_at > clock_timestamp()
       or v_root.created_at <= clock_timestamp() - interval '10 minutes' then
      return null;
    end if;

    v_depth := v_parent.group_depth + 1;
    v_origin := v_parent.group_origin;
    v_parent_event := v_parent.event;
  else
    return null;
  end if;

  select count(*) into v_used
    from atum.matrix_invocations
   where room = p_room
     and group_origin = v_origin
     and group_mode = 'peer_bot';
  if v_used >= 6 then
    return null;
  end if;

  v_hash := md5(p_room || ':' || p_event || ':' || p_agent::text)
         || md5(p_sender_mxid || ':' || v_room.revision::text);

  -- Fires 0200's matrix_group_claim_cap() BEFORE INSERT trigger (PT429 room_cap)
  -- and 0455's updated agent_runtime_old_path_gate() for Hermes runtimes.
  insert into atum.matrix_invocations (
    room, event, agent, owner, executor, request_hash,
    sender_device, agent_device, fence, state, expires_at,
    group_mode, group_origin, group_depth, group_parent,
    peer_bot_revision, peer_bot_done
  ) values (
    p_room, p_event, p_agent, p_owner, null, v_hash,
    'peer_bot', 'peer_bot', gen_random_uuid(), 'claimed',
    clock_timestamp() + interval '150 seconds',
    'peer_bot', v_origin, v_depth, v_parent_event,
    v_room.revision, false
  )
  returning * into v_inserted;

  return jsonb_build_object(
    'mode', 'peer_bot',
    'room', p_room,
    'event', p_event,
    'sender', p_sender_mxid,
    'revision', v_room.revision,
    'fence', v_inserted.fence,
    'depth', v_inserted.group_depth,
    'origin', v_inserted.group_origin,
    'max_depth', v_room.max_depth,
    'remaining_hops', greatest(0, v_room.max_depth - v_inserted.group_depth),
    'owner_scope', v_owner_scope,
    'owner_name', v_owner_name,
    'peer_owner_name', v_peer_owner_name,
    'initiator_mxid', v_room.initiator_mxid,
    'peer_mxid', v_room.peer_mxid,
    'initiator_agent_mxid', v_room.initiator_agent_mxid,
    'peer_agent_mxid', v_room.peer_agent_mxid,
    'other_agent_mxid', v_other_agent_mxid,
    'state', 'reserved',
    'answer', null,
    'publication', null,
    'done', false,
    'published_event', null,
    'duplicate', false
  );
end $$;

create function atum.peer_bot_turn_check(
  p_owner uuid,
  p_agent uuid,
  p_room text,
  p_event text,
  p_revision bigint
) returns boolean language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select exists (
    select 1
      from atum_private.peer_bot_rooms r
      join atum_private.agent_runtime rt
        on rt.owner = p_owner and rt.agent = p_agent
       and rt.runtime = 'hermes' and rt.state = 'active' and rt.desired = 'running'
      join atum.matrix_invocations i
        on i.room = p_room and i.event = p_event and i.agent = p_agent
       and i.owner = p_owner and i.group_mode = 'peer_bot'
       and i.peer_bot_revision = p_revision
     where r.room = p_room
       and r.initiator_state = 'active'
       and r.peer_state = 'active'
       and r.revision = p_revision
       and (
         (r.initiator_owner = p_owner and r.initiator_agent = p_agent)
         or (r.peer_owner = p_owner and r.peer_agent = p_agent)
       )
  )
$$;

create function atum.peer_bot_turn_complete(
  p_owner uuid,
  p_agent uuid,
  p_room text,
  p_event text,
  p_revision bigint,
  p_phase text,
  p_answer text,
  p_publication jsonb,
  p_published_event text,
  p_done boolean
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_room atum_private.peer_bot_rooms;
  v_row atum.matrix_invocations;
begin
  if p_phase is null or p_phase not in ('running', 'completed', 'delivered') then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  -- Identical lock ordering across all room-scoped RPCs: advisory lock -> peer_bot_rooms -> matrix_invocations.
  perform pg_advisory_xact_lock(hashtextextended('atum.peer-bot-room:' || coalesce(p_room, ''), 0));

  select * into v_room from atum_private.peer_bot_rooms where room = p_room for update;
  if not found
     or v_room.initiator_state <> 'active'
     or v_room.peer_state <> 'active'
     or v_room.revision <> p_revision
     or not ((v_room.initiator_owner = p_owner and v_room.initiator_agent = p_agent)
             or (v_room.peer_owner = p_owner and v_room.peer_agent = p_agent))
     or not exists (
       select 1 from atum_private.agent_runtime rt
        where rt.owner = p_owner and rt.agent = p_agent
          and rt.runtime = 'hermes' and rt.state = 'active' and rt.desired = 'running'
     ) then
    raise exception 'peer_bot_revoked';
  end if;

  select * into v_row
    from atum.matrix_invocations
   where room = p_room
     and event = p_event
     and agent = p_agent
     and owner = p_owner
     and group_mode = 'peer_bot'
     and peer_bot_revision = p_revision
     for update;
  if not found then
    raise exception 'peer_bot_event_missing';
  end if;

  if p_phase = 'running' then
    if v_row.state = 'completed' then
      return jsonb_build_object(
        'state', case when v_row.published_event is not null then 'delivered' else 'completed' end,
        'answer', v_row.peer_bot_result,
        'publication', v_row.peer_bot_publication,
        'done', coalesce(v_row.peer_bot_done, false),
        'published_event', v_row.published_event
      );
    end if;
    if v_row.state = 'dispatched' and v_row.expires_at > clock_timestamp() then
      raise exception 'peer_bot_turn_running';
    end if;
    update atum.matrix_invocations
       set state = 'dispatched',
           expires_at = clock_timestamp() + interval '150 seconds'
     where room = p_room and event = p_event and agent = p_agent
    returning * into v_row;
    return jsonb_build_object(
      'state', 'running',
      'answer', null,
      'publication', null,
      'done', false,
      'published_event', null
    );
  elsif p_phase = 'completed' then
    if v_row.state = 'completed' then
      return jsonb_build_object(
        'state', case when v_row.published_event is not null then 'delivered' else 'completed' end,
        'answer', v_row.peer_bot_result,
        'publication', v_row.peer_bot_publication,
        'done', coalesce(v_row.peer_bot_done, false),
        'published_event', v_row.published_event
      );
    end if;
    if p_answer is null or length(p_answer) = 0 then
      raise exception 'peer_bot_result_required';
    end if;
    update atum.matrix_invocations
       set state = 'completed',
           peer_bot_result = p_answer,
           peer_bot_publication = p_publication,
           peer_bot_done = coalesce(p_done, false) or (v_row.group_depth >= v_room.max_depth),
           expires_at = clock_timestamp()
     where room = p_room and event = p_event and agent = p_agent
    returning * into v_row;
    return jsonb_build_object(
      'state', 'completed',
      'answer', v_row.peer_bot_result,
      'publication', v_row.peer_bot_publication,
      'done', coalesce(v_row.peer_bot_done, false),
      'published_event', v_row.published_event
    );
  else
    -- phase = 'delivered'
    if v_row.state <> 'completed' then
      raise exception 'peer_bot_result_missing';
    end if;
    if p_published_event is null
       or p_published_event !~ '^\$[^[:space:]]{1,255}$'
       or p_published_event = p_event then
      raise exception 'matrix_invalid' using errcode = '22023';
    end if;
    update atum.matrix_invocations
       set published_event = coalesce(published_event, p_published_event),
           peer_bot_done = coalesce(v_row.peer_bot_done, false) or coalesce(p_done, false) or (v_row.group_depth >= v_room.max_depth)
     where room = p_room and event = p_event and agent = p_agent
    returning * into v_row;
    return jsonb_build_object(
      'state', 'delivered',
      'answer', v_row.peer_bot_result,
      'publication', v_row.peer_bot_publication,
      'done', coalesce(v_row.peer_bot_done, false),
      'published_event', v_row.published_event
    );
  end if;
end $$;

-- Explicit role grants: client roles get ZERO privileges.
revoke all on function
  atum.peer_bot_propose_context(uuid, uuid, text, text, text, integer, smallint, text),
  atum.peer_bot_accept_context(uuid, uuid, text),
  atum.peer_bot_room_propose(uuid, uuid, text, text, text, integer, smallint, text, text),
  atum.peer_bot_room_accept(uuid, uuid, text, integer, text),
  atum.peer_bot_room_revoke(uuid, uuid, text),
  atum.peer_bot_room_list(uuid, uuid),
  atum.peer_bot_room_classify(uuid, uuid, text),
  atum.peer_bot_turn_admit(uuid, uuid, text, text, text),
  atum.peer_bot_turn_check(uuid, uuid, text, text, bigint),
  atum.peer_bot_turn_complete(uuid, uuid, text, text, bigint, text, text, jsonb, text, boolean)
from public, anon, authenticated;

grant execute on function
  atum.peer_bot_propose_context(uuid, uuid, text, text, text, integer, smallint, text),
  atum.peer_bot_accept_context(uuid, uuid, text),
  atum.peer_bot_room_propose(uuid, uuid, text, text, text, integer, smallint, text, text),
  atum.peer_bot_room_accept(uuid, uuid, text, integer, text),
  atum.peer_bot_room_revoke(uuid, uuid, text),
  atum.peer_bot_room_list(uuid, uuid),
  atum.peer_bot_room_classify(uuid, uuid, text),
  atum.peer_bot_turn_admit(uuid, uuid, text, text, text),
  atum.peer_bot_turn_check(uuid, uuid, text, text, bigint),
  atum.peer_bot_turn_complete(uuid, uuid, text, text, bigint, text, text, jsonb, text, boolean)
to service_role;

-- Match deploy/gateway/billing-login.sql without rollout gap (EXECUTE only; zero raw table grants).
do $$ begin
  if exists(select 1 from pg_roles where rolname = 'atum_gateway_billing') then
    grant execute on function
      atum.peer_bot_room_classify(uuid, uuid, text),
      atum.peer_bot_turn_admit(uuid, uuid, text, text, text),
      atum.peer_bot_turn_check(uuid, uuid, text, text, bigint),
      atum.peer_bot_turn_complete(uuid, uuid, text, text, bigint, text, text, jsonb, text, boolean)
    to atum_gateway_billing;
  end if;
end $$;

notify pgrst, 'reload schema';
commit;
