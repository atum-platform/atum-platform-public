-- REQ-MSG-BOT-INFRA-01 Track B1: Strangers-to-Bot v1 schema, billing pool,
-- turn admission/check/complete RPCs, Synapse policy/discoverable exports,
-- Axis 1/2 hardening (peer-bot PATCH, fundingReady, peerOwnerDisplayName,
-- assistant retirement cleanup, account deletion erasure extension).
-- Single atomic transaction with bounded lock_timeout; constraint validation
-- on existing hermes_usage_keys runs in standalone 0611_strangers_to_bot_validate.sql.
begin;
set local lock_timeout = '5s';

-- 1. Core Strangers-to-Bot tables (server-owned columns only; zero client grants).
create table atum_private.agent_public_access (
  agent uuid primary key references atum.principals(id),
  owner uuid not null references atum.principals(id),
  audience_mode text not null default 'only_me'
    check (audience_mode in ('only_me', 'friends', 'anyone_requests', 'anyone_front_desk')),
  public_discoverable boolean not null default false,
  public_bio text check (public_bio is null or length(public_bio) <= 4000),
  public_greeting text check (public_greeting is null or length(public_greeting) <= 500),
  stranger_monthly_micro_usd bigint not null default 0
    check (stranger_monthly_micro_usd between 0 and 50000000),
  stranger_daily_turns integer not null default 5
    check (stranger_daily_turns between 1 and 50),
  stranger_max_monthly_visitors integer not null default 50
    check (stranger_max_monthly_visitors between 1 and 500),
  payer_mode text not null default 'owner_capped'
    check (payer_mode in ('owner_capped')),
  revision bigint not null default 1 check (revision >= 1),
  updated_at timestamptz not null default clock_timestamp(),
  check (owner <> agent),
  check (audience_mode <> 'only_me' or not public_discoverable),
  check (audience_mode <> 'anyone_front_desk' or stranger_monthly_micro_usd >= 1)
);

create index agent_public_access_owner_idx on atum_private.agent_public_access(owner);

create table atum_private.stranger_sessions (
  id uuid primary key default gen_random_uuid(),
  owner uuid not null references atum.principals(id),
  agent uuid not null references atum.principals(id),
  visitor_principal uuid not null references atum.principals(id),
  visitor_mxid text not null check (visitor_mxid ~ '^@[^[:space:],]{1,255}:[^[:space:],]{1,255}$'),
  room text not null check (room ~ '^![^[:space:],]{1,255}:[^[:space:],]{1,255}$'),
  state text not null check (state in ('pending_approval', 'active', 'paused', 'blocked', 'promoted_guest')),
  intro_note text check (intro_note is null or length(intro_note) <= 500),
  daily_turns_limit integer not null default 5 check (daily_turns_limit between 1 and 50),
  revision bigint not null default 1 check (revision >= 1),
  created_at timestamptz not null default clock_timestamp(),
  last_activity_at timestamptz not null default clock_timestamp(),
  revoked_at timestamptz,
  unique (agent, visitor_principal),
  unique (agent, room),
  check (owner <> visitor_principal),
  check (owner <> agent)
);

create index stranger_sessions_owner_agent_idx
  on atum_private.stranger_sessions(owner, agent, state, created_at desc);
create index stranger_sessions_agent_created_idx
  on atum_private.stranger_sessions(agent, created_at);

create table atum_private.agent_stranger_blocks (
  id uuid primary key default gen_random_uuid(),
  owner uuid not null references atum.principals(id),
  agent uuid references atum.principals(id),
  visitor_principal uuid not null references atum.principals(id),
  visitor_mxid text not null check (visitor_mxid ~ '^@[^[:space:],]{1,255}:[^[:space:],]{1,255}$'),
  created_at timestamptz not null default clock_timestamp(),
  check (owner <> visitor_principal)
);

create unique index agent_stranger_blocks_unique_idx
  on atum_private.agent_stranger_blocks(
    owner,
    coalesce(agent, '00000000-0000-0000-0000-000000000000'::uuid),
    visitor_principal
  );

create table atum_private.stranger_events (
  agent uuid not null references atum.principals(id),
  room text not null check (room ~ '^![^[:space:],]{1,255}:[^[:space:],]{1,255}$'),
  event text not null check (event ~ '^\$[^[:space:]]{1,255}$'),
  session uuid not null references atum_private.stranger_sessions(id),
  revision bigint not null check (revision >= 1),
  turn_day date not null,
  state text not null default 'reserved'
    check (state in ('reserved', 'running', 'completed', 'delivered')),
  result text,
  publication jsonb,
  lease_until timestamptz,
  created_at timestamptz not null default clock_timestamp(),
  primary key (agent, room, event)
);

create index stranger_events_session_day_idx
  on atum_private.stranger_events(session, turn_day);

create table atum_private.stranger_key_months (
  key_hash text not null references atum_private.hermes_usage_keys(key_hash),
  month date not null,
  baseline bigint not null check (baseline >= 0),
  primary key (key_hash, month)
);

alter table atum_private.agent_public_access enable row level security;
alter table atum_private.stranger_sessions enable row level security;
alter table atum_private.agent_stranger_blocks enable row level security;
alter table atum_private.stranger_events enable row level security;
alter table atum_private.stranger_key_months enable row level security;

revoke all on
  atum_private.agent_public_access,
  atum_private.stranger_sessions,
  atum_private.agent_stranger_blocks,
  atum_private.stranger_events,
  atum_private.stranger_key_months
from public, anon, authenticated, service_role;

-- 2. Extend hermes_usage_keys for stranger_pool keys (NOT VALID here; validated in 0611).
alter table atum_private.hermes_usage_keys
  drop constraint hermes_usage_keys_audience_type_check,
  add constraint hermes_usage_keys_audience_type_check
    check (audience_type in ('owner', 'company', 'guest', 'stranger_pool')) not valid,
  drop constraint hermes_usage_scope,
  add constraint hermes_usage_scope
    check (
      (audience_type = 'guest')
      or (audience_type = 'stranger_pool' and audience_scope_id = agent)
      or (audience_type in ('owner', 'company') and payer = audience_scope_id)
    ) not valid;

create unique index hermes_one_stranger_pool_key
  on atum_private.hermes_usage_keys(audience_scope_id)
  where audience_type = 'stranger_pool' and (state->>'final')::boolean is not true;

-- 3. Internal funding readiness helpers (strictly Proton-backed; never subscription keys).
create function atum_private.owner_chat_key_funding_ready(p_owner uuid) returns boolean
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select exists (
    select 1
      from atum_private.hermes_usage_keys k
     where k.payer = p_owner
       and k.purpose = 'chat'
       and k.audience_type = 'owner'
       and (k.state->>'final')::boolean is not true
       and k.sealed_key is not null
       and (k.state->>'provider_disabled')::boolean is false
       and k.state->>'disable_reason' is null
       and coalesce((k.state->>'applied_rev')::bigint, -1) >= 0
       and coalesce((k.state->>'applied_limit')::bigint, 0) > coalesce((k.state->>'settled')::bigint, 0)
  )
$$;

create function atum_private.stranger_pool_funding_ready(p_owner uuid, p_agent uuid) returns boolean
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_key record;
  v_stopped boolean;
  v_available bigint;
begin
  if p_owner is null or p_agent is null then
    return false;
  end if;
  select exists (
    select 1 from atum_private.hermes_payer_stops where payer = p_owner
  ) into v_stopped;
  if v_stopped then
    return false;
  end if;
  select k.state, k.sealed_key into v_key
    from atum_private.hermes_usage_keys k
   where k.payer = p_owner
     and k.agent = p_agent
     and k.audience_type = 'stranger_pool'
     and k.audience_scope_id = p_agent
     and (k.state->>'final')::boolean is not true
   limit 1;
  if found then
    return v_key.sealed_key is not null
      and (v_key.state->>'provider_disabled')::boolean is false
      and v_key.state->>'disable_reason' is null
      and coalesce((v_key.state->>'applied_limit')::bigint, 0) > coalesce((v_key.state->>'settled')::bigint, 0);
  end if;
  v_available := coalesce((ledger._balances(p_owner)->>'available')::bigint, 0);
  return v_available > 0;
end $$;

revoke all on function
  atum_private.owner_chat_key_funding_ready(uuid),
  atum_private.stranger_pool_funding_ready(uuid, uuid)
from public, anon, authenticated, service_role;

-- 4. Gateway billing & turn authority RPCs (service_role + atum_gateway_billing).
create function atum.stranger_usage_ceiling(p_owner uuid, p_agent uuid, p_key text)
returns bigint language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_access atum_private.agent_public_access;
  v_baseline bigint;
  v_month date := date_trunc('month', clock_timestamp() at time zone 'UTC')::date;
begin
  if p_owner is null or p_agent is null or p_key is null then
    return null;
  end if;
  select * into v_access
    from atum_private.agent_public_access
   where agent = p_agent and owner = p_owner
     for share;
  if not found
     or v_access.audience_mode not in ('anyone_requests', 'anyone_front_desk')
     or v_access.stranger_monthly_micro_usd <= 0 then
    return null;
  end if;
  perform 1 from atum_private.hermes_usage_keys
   where key_hash = p_key
     and payer = p_owner
     and agent = p_agent
     and audience_type = 'stranger_pool'
     and audience_scope_id = p_agent
     and (state->>'final')::boolean is not true;
  if not found then
    return null;
  end if;
  perform 1 from atum_private.agent_runtime
   where owner = p_owner and agent = p_agent and runtime = 'hermes' and state = 'active'
     for share;
  if not found then
    return null;
  end if;
  perform 1 from atum.assistants
   where owner_principal = p_owner and principal = p_agent and status = 'active';
  if not found then
    return null;
  end if;
  select m.baseline into v_baseline
    from atum_private.stranger_key_months m
   where m.key_hash = p_key and m.month = v_month;
  if v_baseline is null then
    return null;
  end if;
  return v_baseline + v_access.stranger_monthly_micro_usd;
end $$;

create function atum.stranger_turn_admit(
  p_owner uuid,
  p_agent uuid,
  p_room text,
  p_sender_mxid text,
  p_event text
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_session atum_private.stranger_sessions;
  v_access atum_private.agent_public_access;
  v_existing atum_private.stranger_events;
  v_owner_mxid text;
  v_owner_name text;
  v_day date := (clock_timestamp() at time zone 'UTC')::date;
  v_limit integer;
  v_used integer;
begin
  if p_owner is null or p_agent is null
     or p_room is null or p_room !~ '^![^[:space:],]{1,255}:[^[:space:],]{1,255}$'
     or p_sender_mxid is null or p_sender_mxid !~ '^@[^[:space:],]{1,255}:[^[:space:],]{1,255}$'
     or p_event is null or p_event !~ '^\$[^[:space:]]{1,255}$' then
    return null;
  end if;

  perform pg_advisory_xact_lock(
    hashtextextended('atum.stranger-room:' || p_agent::text || ':' || p_room, 0)
  );

  if not exists (
    select 1 from atum_private.agent_runtime
     where owner = p_owner and agent = p_agent and runtime = 'hermes'
       and state = 'active' and desired = 'running'
  ) or not exists (
    select 1 from atum.assistants
     where owner_principal = p_owner and principal = p_agent and status = 'active'
  ) then
    return null;
  end if;

  select * into v_session
    from atum_private.stranger_sessions
   where owner = p_owner
     and agent = p_agent
     and room = p_room
     and visitor_mxid = p_sender_mxid
     for update;
  if not found then
    return null;
  end if;

  if exists (
    select 1 from atum_private.agent_stranger_blocks b
     where b.owner = p_owner
       and (b.agent is null or b.agent = p_agent)
       and b.visitor_principal = v_session.visitor_principal
  ) then
    return null;
  end if;

  select * into v_access
    from atum_private.agent_public_access
   where agent = p_agent and owner = p_owner
     for share;
  if not found then
    return null;
  end if;

  select h.matrix_user into v_owner_mxid
    from atum_private.human_matrix_users h
   where h.principal = p_owner
     and h.issuer = 'https://auth.atumplatform.com/'
   limit 1;
  v_owner_name := atum_private.guest_owner_display_name(p_owner, v_owner_mxid);

  if v_session.state = 'pending_approval' then
    if v_access.audience_mode not in ('anyone_requests', 'anyone_front_desk') then
      return null;
    end if;
    return jsonb_build_object(
      'mode', 'stranger',
      'status', 'pending_approval',
      'session', v_session.id,
      'revision', v_session.revision,
      'room', p_room,
      'event', p_event,
      'sender', p_sender_mxid,
      'owner_name', v_owner_name,
      'public_greeting', v_access.public_greeting
    );
  end if;

  -- Strict 0604 isolation: paid stranger turns run ONLY when active AND
  -- audience_mode in ('anyone_requests', 'anyone_front_desk') AND monthly cap > 0.
  if v_session.state <> 'active'
     or v_access.audience_mode not in ('anyone_requests', 'anyone_front_desk')
     or v_access.stranger_monthly_micro_usd <= 0 then
    return null;
  end if;

  v_limit := least(v_session.daily_turns_limit, v_access.stranger_daily_turns);

  select * into v_existing
    from atum_private.stranger_events
   where agent = p_agent and room = p_room and event = p_event;
  if found then
    if v_existing.session <> v_session.id or v_existing.revision <> v_session.revision then
      return null;
    end if;
    select count(*)::integer into v_used
      from atum_private.stranger_events
     where session = v_session.id and turn_day = v_existing.turn_day;
    return jsonb_build_object(
      'mode', 'stranger',
      'status', 'admitted',
      'session', v_session.id,
      'revision', v_session.revision,
      'room', p_room,
      'event', p_event,
      'sender', p_sender_mxid,
      'state', v_existing.state,
      'answer', v_existing.result,
      'publication', v_existing.publication,
      'duplicate', (v_existing.state = 'delivered'),
      'public_bio', v_access.public_bio,
      'owner_name', v_owner_name,
      'daily_turns_limit', v_limit,
      'daily_turns_used', v_used
    );
  end if;

  select count(*)::integer into v_used
    from atum_private.stranger_events
   where session = v_session.id and turn_day = v_day;
  if v_used >= v_limit then
    return jsonb_build_object(
      'mode', 'stranger',
      'status', 'daily_cap_exceeded',
      'session', v_session.id,
      'revision', v_session.revision,
      'room', p_room,
      'event', p_event,
      'sender', p_sender_mxid,
      'owner_name', v_owner_name,
      'daily_turns_limit', v_limit,
      'daily_turns_used', v_used
    );
  end if;

  insert into atum_private.stranger_events (
    agent, room, event, session, revision, turn_day, state
  ) values (
    p_agent, p_room, p_event, v_session.id, v_session.revision, v_day, 'reserved'
  );

  update atum_private.stranger_sessions
     set last_activity_at = clock_timestamp()
   where id = v_session.id;

  return jsonb_build_object(
    'mode', 'stranger',
    'status', 'admitted',
    'session', v_session.id,
    'revision', v_session.revision,
    'room', p_room,
    'event', p_event,
    'sender', p_sender_mxid,
    'state', 'reserved',
    'answer', null,
    'publication', null,
    'duplicate', false,
    'public_bio', v_access.public_bio,
    'owner_name', v_owner_name,
    'daily_turns_limit', v_limit,
    'daily_turns_used', v_used + 1
  );
end $$;

create function atum.stranger_turn_check(
  p_owner uuid,
  p_agent uuid,
  p_room text,
  p_event text,
  p_revision bigint
) returns boolean language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select exists (
    select 1
      from atum_private.stranger_sessions s
      join atum_private.agent_public_access a
        on a.agent = s.agent and a.owner = s.owner
       and a.audience_mode in ('anyone_requests', 'anyone_front_desk')
       and a.stranger_monthly_micro_usd > 0
      join atum_private.agent_runtime rt
        on rt.owner = p_owner and rt.agent = p_agent
       and rt.runtime = 'hermes' and rt.state = 'active' and rt.desired = 'running'
      join atum.assistants ast
        on ast.owner_principal = p_owner and ast.principal = p_agent and ast.status = 'active'
      join atum_private.stranger_events e
        on e.agent = p_agent and e.room = p_room and e.event = p_event
       and e.session = s.id and e.revision = p_revision
     where s.owner = p_owner
       and s.agent = p_agent
       and s.room = p_room
       and s.state = 'active'
       and s.revision = p_revision
       and not exists (
         select 1 from atum_private.agent_stranger_blocks b
          where b.owner = p_owner
            and (b.agent is null or b.agent = p_agent)
            and b.visitor_principal = s.visitor_principal
       )
  )
$$;

create function atum.stranger_turn_complete(
  p_owner uuid,
  p_agent uuid,
  p_room text,
  p_event text,
  p_revision bigint,
  p_phase text,
  p_answer text,
  p_publication jsonb
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_row atum_private.stranger_events;
begin
  if p_phase is null or p_phase not in ('running', 'completed', 'delivered') then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  perform pg_advisory_xact_lock(
    hashtextextended('atum.stranger-room:' || coalesce(p_agent::text, '') || ':' || coalesce(p_room, ''), 0)
  );

  if not atum.stranger_turn_check(p_owner, p_agent, p_room, p_event, p_revision) then
    raise exception 'stranger_revoked';
  end if;

  select * into v_row
    from atum_private.stranger_events
   where agent = p_agent and room = p_room and event = p_event and revision = p_revision
     for update;
  if not found then
    raise exception 'stranger_event_missing';
  end if;

  if p_phase = 'running' then
    if v_row.state in ('completed', 'delivered') then
      return jsonb_build_object(
        'state', v_row.state,
        'answer', v_row.result,
        'publication', v_row.publication
      );
    end if;
    if v_row.state = 'running' and v_row.lease_until is not null and v_row.lease_until > clock_timestamp() then
      raise exception 'stranger_turn_running';
    end if;
    update atum_private.stranger_events
       set state = 'running',
           lease_until = clock_timestamp() + interval '150 seconds'
     where agent = p_agent and room = p_room and event = p_event
    returning * into v_row;
  elsif p_phase = 'completed' then
    if v_row.state in ('completed', 'delivered') then
      return jsonb_build_object(
        'state', v_row.state,
        'answer', v_row.result,
        'publication', v_row.publication
      );
    end if;
    if p_answer is null or length(p_answer) = 0 then
      raise exception 'stranger_result_required';
    end if;
    update atum_private.stranger_events
       set state = 'completed',
           result = p_answer,
           publication = p_publication,
           lease_until = null
     where agent = p_agent and room = p_room and event = p_event
    returning * into v_row;
  else
    if v_row.state not in ('completed', 'delivered') then
      raise exception 'stranger_result_missing';
    end if;
    update atum_private.stranger_events
       set state = 'delivered'
     where agent = p_agent and room = p_room and event = p_event
    returning * into v_row;
  end if;

  return jsonb_build_object(
    'state', v_row.state,
    'answer', v_row.result,
    'publication', v_row.publication
  );
end $$;

-- 5. Shell / Service RPCs for Access Policy, Stranger Management, and Public Start.
create function atum.agent_public_access_read(p_owner uuid, p_agent uuid)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_row atum_private.agent_public_access;
begin
  if p_owner is null or p_agent is null then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;
  if not exists (
    select 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active'
  ) or not exists (
    select 1 from atum.principals where id = p_agent and kind = 'agent' and state = 'active'
  ) or not exists (
    select 1 from atum.assistants where owner_principal = p_owner and principal = p_agent and status = 'active'
  ) or not exists (
    select 1 from atum_private.agent_runtime where owner = p_owner and agent = p_agent and runtime = 'hermes'
  ) then
    raise exception 'matrix_denied';
  end if;

  select * into v_row
    from atum_private.agent_public_access
   where agent = p_agent and owner = p_owner;

  if not found then
    return jsonb_build_object(
      'audienceMode', 'only_me',
      'publicDiscoverable', false,
      'publicBio', null,
      'publicGreeting', null,
      'strangerMonthlyMicroUsd', 0,
      'strangerDailyTurns', 5,
      'strangerMaxMonthlyVisitors', 50,
      'payerMode', 'owner_capped',
      'fundingReady', atum_private.stranger_pool_funding_ready(p_owner, p_agent),
      'revision', 0
    );
  end if;

  return jsonb_build_object(
    'audienceMode', v_row.audience_mode,
    'publicDiscoverable', v_row.public_discoverable,
    'publicBio', v_row.public_bio,
    'publicGreeting', v_row.public_greeting,
    'strangerMonthlyMicroUsd', v_row.stranger_monthly_micro_usd,
    'strangerDailyTurns', v_row.stranger_daily_turns,
    'strangerMaxMonthlyVisitors', v_row.stranger_max_monthly_visitors,
    'payerMode', v_row.payer_mode,
    'fundingReady', atum_private.stranger_pool_funding_ready(p_owner, p_agent),
    'revision', v_row.revision
  );
end $$;

create function atum.agent_public_access_write(
  p_owner uuid,
  p_agent uuid,
  p_expected_revision bigint,
  p_input jsonb
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_existing atum_private.agent_public_access;
  v_row atum_private.agent_public_access;
  v_cur_rev bigint;
  v_mode text;
  v_discoverable boolean;
  v_bio text;
  v_greeting text;
  v_monthly bigint;
  v_daily integer;
  v_max_visitors integer;
begin
  if p_owner is null or p_agent is null or p_expected_revision is null or p_expected_revision < 0
     or p_input is null or jsonb_typeof(p_input) <> 'object' then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  if p_input - array[
    'audienceMode', 'publicDiscoverable', 'publicBio', 'publicGreeting',
    'strangerMonthlyMicroUsd', 'strangerDailyTurns', 'strangerMaxMonthlyVisitors'
  ] <> '{}'::jsonb then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  v_mode := p_input->>'audienceMode';
  if v_mode is null or v_mode not in ('only_me', 'friends', 'anyone_requests', 'anyone_front_desk') then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  if not exists (
    select 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active'
  ) or not exists (
    select 1 from atum.principals where id = p_agent and kind = 'agent' and state = 'active'
  ) or not exists (
    select 1 from atum.assistants where owner_principal = p_owner and principal = p_agent and status = 'active'
  ) or not exists (
    select 1 from atum_private.agent_runtime
     where owner = p_owner and agent = p_agent and runtime = 'hermes'
       and (v_mode = 'only_me' or state = 'active')
  ) then
    raise exception 'matrix_denied';
  end if;

  perform pg_advisory_xact_lock(
    hashtextextended('atum.agent-public-access:' || p_agent::text, 0)
  );

  select * into v_existing
    from atum_private.agent_public_access
   where agent = p_agent and owner = p_owner
     for update;
  v_cur_rev := coalesce(v_existing.revision, 0);
  if v_cur_rev <> p_expected_revision then
    raise exception 'matrix_conflict' using errcode = 'PT409';
  end if;

  if p_input ? 'publicDiscoverable' then
    if jsonb_typeof(p_input->'publicDiscoverable') <> 'boolean' then
      raise exception 'matrix_invalid' using errcode = '22023';
    end if;
    v_discoverable := (p_input->>'publicDiscoverable')::boolean;
  else
    v_discoverable := coalesce(v_existing.public_discoverable, false);
    if v_mode = 'only_me' then
      v_discoverable := false;
    end if;
  end if;
  if v_mode = 'only_me' and v_discoverable then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  if p_input ? 'publicBio' then
    if jsonb_typeof(p_input->'publicBio') = 'null' then
      v_bio := null;
    elsif jsonb_typeof(p_input->'publicBio') = 'string' then
      v_bio := nullif(btrim(p_input->>'publicBio'), '');
    else
      raise exception 'matrix_invalid' using errcode = '22023';
    end if;
  else
    v_bio := v_existing.public_bio;
  end if;
  if v_bio is not null and length(v_bio) > 4000 then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  if p_input ? 'publicGreeting' then
    if jsonb_typeof(p_input->'publicGreeting') = 'null' then
      v_greeting := null;
    elsif jsonb_typeof(p_input->'publicGreeting') = 'string' then
      v_greeting := nullif(btrim(p_input->>'publicGreeting'), '');
    else
      raise exception 'matrix_invalid' using errcode = '22023';
    end if;
  else
    v_greeting := v_existing.public_greeting;
  end if;
  if v_greeting is not null and length(v_greeting) > 500 then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  if p_input ? 'strangerMonthlyMicroUsd' then
    if jsonb_typeof(p_input->'strangerMonthlyMicroUsd') <> 'number'
       or (p_input->>'strangerMonthlyMicroUsd') !~ '^[0-9]+$' then
      raise exception 'matrix_invalid' using errcode = '22023';
    end if;
    v_monthly := (p_input->>'strangerMonthlyMicroUsd')::bigint;
  else
    v_monthly := coalesce(v_existing.stranger_monthly_micro_usd, 0);
  end if;
  if v_monthly not between 0 and 50000000 then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;
  if v_mode = 'anyone_front_desk' and v_monthly < 1 then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  if p_input ? 'strangerDailyTurns' then
    if jsonb_typeof(p_input->'strangerDailyTurns') <> 'number'
       or (p_input->>'strangerDailyTurns') !~ '^[0-9]+$' then
      raise exception 'matrix_invalid' using errcode = '22023';
    end if;
    v_daily := (p_input->>'strangerDailyTurns')::integer;
  else
    v_daily := coalesce(v_existing.stranger_daily_turns, 5);
  end if;
  if v_daily not between 1 and 50 then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  if p_input ? 'strangerMaxMonthlyVisitors' then
    if jsonb_typeof(p_input->'strangerMaxMonthlyVisitors') <> 'number'
       or (p_input->>'strangerMaxMonthlyVisitors') !~ '^[0-9]+$' then
      raise exception 'matrix_invalid' using errcode = '22023';
    end if;
    v_max_visitors := (p_input->>'strangerMaxMonthlyVisitors')::integer;
  else
    v_max_visitors := coalesce(v_existing.stranger_max_monthly_visitors, 50);
  end if;
  if v_max_visitors not between 1 and 500 then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  if v_existing.agent is null then
    insert into atum_private.agent_public_access (
      agent, owner, audience_mode, public_discoverable, public_bio, public_greeting,
      stranger_monthly_micro_usd, stranger_daily_turns, stranger_max_monthly_visitors,
      payer_mode, revision, updated_at
    ) values (
      p_agent, p_owner, v_mode, v_discoverable, v_bio, v_greeting,
      v_monthly, v_daily, v_max_visitors,
      'owner_capped', 1, clock_timestamp()
    )
    returning * into v_row;
  else
    update atum_private.agent_public_access
       set audience_mode = v_mode,
           public_discoverable = v_discoverable,
           public_bio = v_bio,
           public_greeting = v_greeting,
           stranger_monthly_micro_usd = v_monthly,
           stranger_daily_turns = v_daily,
           stranger_max_monthly_visitors = v_max_visitors,
           revision = revision + 1,
           updated_at = clock_timestamp()
     where agent = p_agent and owner = p_owner
    returning * into v_row;
  end if;

  -- Immediately notify the billing cap outbox so leaving anyone_front_desk or
  -- changing the monthly pool cap disables/updates the stranger_pool key on next tick.
  if v_existing.agent is null
     or v_existing.audience_mode is distinct from v_row.audience_mode
     or v_existing.stranger_monthly_micro_usd is distinct from v_row.stranger_monthly_micro_usd then
    update atum_private.hermes_cap_outbox
       set revision = revision + 1
     where audience_type = 'stranger_pool'
       and audience_scope_id = p_agent;
  end if;

  return jsonb_build_object(
    'audienceMode', v_row.audience_mode,
    'publicDiscoverable', v_row.public_discoverable,
    'publicBio', v_row.public_bio,
    'publicGreeting', v_row.public_greeting,
    'strangerMonthlyMicroUsd', v_row.stranger_monthly_micro_usd,
    'strangerDailyTurns', v_row.stranger_daily_turns,
    'strangerMaxMonthlyVisitors', v_row.stranger_max_monthly_visitors,
    'payerMode', v_row.payer_mode,
    'fundingReady', atum_private.stranger_pool_funding_ready(p_owner, p_agent),
    'revision', v_row.revision
  );
end $$;

create function atum.agent_strangers_list(p_owner uuid, p_agent uuid)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_month date := date_trunc('month', clock_timestamp() at time zone 'UTC')::date;
  v_sessions jsonb;
  v_blocked jsonb;
  v_spend bigint := 0;
  v_cap bigint := 0;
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

  select coalesce(
    jsonb_agg(
      jsonb_build_object(
        'id', s.id,
        'visitorMxid', s.visitor_mxid,
        'visitorDisplayName', atum_private.guest_owner_display_name(s.visitor_principal, s.visitor_mxid),
        'room', s.room,
        'state', s.state,
        'introNote', s.intro_note,
        'dailyTurnsLimit', s.daily_turns_limit,
        'revision', s.revision,
        'createdAt', s.created_at,
        'lastActivityAt', s.last_activity_at,
        'revokedAt', s.revoked_at
      )
      order by s.last_activity_at desc, s.created_at desc, s.id asc
    ),
    '[]'::jsonb
  ) into v_sessions
  from atum_private.stranger_sessions s
  where s.owner = p_owner and s.agent = p_agent;

  select coalesce(
    jsonb_agg(
      jsonb_build_object(
        'id', b.id,
        'agent', b.agent,
        'scope', case when b.agent is null then 'all_assistants' else 'assistant' end,
        'visitorMxid', b.visitor_mxid,
        'visitorDisplayName', atum_private.guest_owner_display_name(b.visitor_principal, b.visitor_mxid),
        'createdAt', b.created_at
      )
      order by b.created_at desc, b.id asc
    ),
    '[]'::jsonb
  ) into v_blocked
  from atum_private.agent_stranger_blocks b
  where b.owner = p_owner and (b.agent is null or b.agent = p_agent);

  select coalesce(a.stranger_monthly_micro_usd, 0) into v_cap
    from atum_private.agent_public_access a
   where a.owner = p_owner and a.agent = p_agent;
  v_cap := coalesce(v_cap, 0);

  select greatest(0, coalesce((k.state->>'settled')::bigint, 0) - m.baseline) into v_spend
    from atum_private.hermes_usage_keys k
    join atum_private.stranger_key_months m on m.key_hash = k.key_hash and m.month = v_month
   where k.payer = p_owner
     and k.agent = p_agent
     and k.audience_type = 'stranger_pool'
     and k.audience_scope_id = p_agent
     and (k.state->>'final')::boolean is not true
   limit 1;
  v_spend := coalesce(v_spend, 0);

  return jsonb_build_object(
    'sessions', v_sessions,
    'blocked', v_blocked,
    'monthlySpendMicroUsd', v_spend,
    'monthlyCapMicroUsd', v_cap
  );
end $$;

create function atum.agent_stranger_approve(
  p_owner uuid,
  p_agent uuid,
  p_session uuid,
  p_promote_to_guest boolean default false,
  p_monthly_micro_usd bigint default null
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_session atum_private.stranger_sessions;
  v_access atum_private.agent_public_access;
  v_guest atum_private.guest_contacts;
  v_promote boolean := coalesce(p_promote_to_guest, false);
begin
  if p_owner is null or p_agent is null or p_session is null then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;
  if not v_promote and p_monthly_micro_usd is not null then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;
  if v_promote and (p_monthly_micro_usd is null or p_monthly_micro_usd not between 1 and 10000000) then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  if not exists (
    select 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active'
  ) or not exists (
    select 1 from atum.principals where id = p_agent and kind = 'agent' and state = 'active'
  ) or not exists (
    select 1 from atum.assistants where owner_principal = p_owner and principal = p_agent and status = 'active'
  ) or not exists (
    select 1 from atum_private.agent_runtime
     where owner = p_owner and agent = p_agent and runtime = 'hermes' and state = 'active'
  ) then
    raise exception 'matrix_denied';
  end if;

  perform pg_advisory_xact_lock(
    hashtextextended('atum.stranger-session:' || p_session::text, 0)
  );

  select * into v_session
    from atum_private.stranger_sessions
   where id = p_session and owner = p_owner and agent = p_agent
     for update;
  if not found then
    raise exception 'matrix_not_found';
  end if;

  if v_session.state = 'blocked' or exists (
    select 1 from atum_private.agent_stranger_blocks b
     where b.owner = p_owner
       and (b.agent is null or b.agent = p_agent)
       and b.visitor_principal = v_session.visitor_principal
  ) then
    raise exception 'matrix_conflict' using errcode = 'PT409';
  end if;

  if v_promote then
    insert into atum_private.guest_contacts (owner, agent, mxid, room, enabled, monthly_micro_usd)
    values (p_owner, p_agent, v_session.visitor_mxid, v_session.room, true, p_monthly_micro_usd)
    on conflict (agent, mxid) do update
      set room = excluded.room,
          enabled = true,
          monthly_micro_usd = excluded.monthly_micro_usd,
          revision = guest_contacts.revision + 1
      where guest_contacts.owner = p_owner
    returning * into v_guest;
    if v_guest.id is null then
      raise exception 'matrix_denied';
    end if;
    update atum_private.hermes_cap_outbox
       set revision = revision + 1
     where audience_type = 'guest' and audience_scope_id = v_guest.id;

    update atum_private.stranger_sessions
       set state = 'promoted_guest',
           revision = revision + 1,
           revoked_at = null,
           last_activity_at = clock_timestamp()
     where id = v_session.id
    returning * into v_session;

    return jsonb_build_object(
      'session', jsonb_build_object(
        'id', v_session.id,
        'visitorMxid', v_session.visitor_mxid,
        'room', v_session.room,
        'state', v_session.state,
        'dailyTurnsLimit', v_session.daily_turns_limit,
        'revision', v_session.revision
      ),
      'promotedToGuest', true,
      'guestContact', to_jsonb(v_guest)
    );
  end if;

  -- Strict Public-only fence: approving transitions state -> 'active' and NEVER touches guest_contacts.
  -- Fail closed when the assistant has no stranger pool budget instead of creating a dead active session.
  if v_session.state = 'promoted_guest' then
    raise exception 'matrix_conflict' using errcode = 'PT409';
  end if;
  select * into v_access
    from atum_private.agent_public_access
   where agent = p_agent and owner = p_owner
     for share;
  if not found or v_access.audience_mode not in ('anyone_requests', 'anyone_front_desk') then
    raise exception 'matrix_conflict' using errcode = 'PT409';
  end if;
  if v_access.stranger_monthly_micro_usd <= 0 then
    raise exception 'stranger_funding_required' using errcode = 'PT409';
  end if;
  if v_session.state in ('pending_approval', 'paused') then
    update atum_private.stranger_sessions
       set state = 'active',
           revision = revision + 1,
           revoked_at = null,
           last_activity_at = clock_timestamp()
     where id = v_session.id
    returning * into v_session;
  end if;

  return jsonb_build_object(
    'session', jsonb_build_object(
      'id', v_session.id,
      'visitorMxid', v_session.visitor_mxid,
      'room', v_session.room,
      'state', v_session.state,
      'dailyTurnsLimit', v_session.daily_turns_limit,
      'revision', v_session.revision
    ),
    'promotedToGuest', false,
    'guestContact', null
  );
end $$;

create function atum.agent_stranger_block(
  p_owner uuid,
  p_agent uuid,
  p_session uuid,
  p_block_all_assistants boolean default false
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_session atum_private.stranger_sessions;
  v_block_all boolean := coalesce(p_block_all_assistants, false);
  v_agent_mas_user text;
  v_agent_mxid text;
  v_disabled_contacts uuid[];
begin
  if p_owner is null or p_agent is null or p_session is null then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;
  if not exists (
    select 1 from atum_private.agent_runtime
     where owner = p_owner and agent = p_agent and runtime = 'hermes'
  ) then
    raise exception 'matrix_denied';
  end if;

  perform pg_advisory_xact_lock(
    hashtextextended('atum.stranger-session:' || p_session::text, 0)
  );

  select * into v_session
    from atum_private.stranger_sessions
   where id = p_session and owner = p_owner and agent = p_agent
     for update;
  if not found then
    raise exception 'matrix_not_found';
  end if;

  insert into atum_private.agent_stranger_blocks (owner, agent, visitor_principal, visitor_mxid)
  values (
    p_owner,
    case when v_block_all then null else p_agent end,
    v_session.visitor_principal,
    v_session.visitor_mxid
  )
  on conflict (owner, coalesce(agent, '00000000-0000-0000-0000-000000000000'::uuid), visitor_principal)
  do nothing;

  if v_block_all then
    update atum_private.stranger_sessions
       set state = 'blocked',
           revision = revision + 1,
           revoked_at = coalesce(revoked_at, clock_timestamp())
     where owner = p_owner
       and visitor_principal = v_session.visitor_principal
       and state <> 'blocked';
    select * into v_session from atum_private.stranger_sessions where id = p_session;
  elsif v_session.state <> 'blocked' then
    update atum_private.stranger_sessions
       set state = 'blocked',
           revision = revision + 1,
           revoked_at = coalesce(revoked_at, clock_timestamp())
     where id = p_session
    returning * into v_session;
  end if;

  with disabled as (
    update atum_private.guest_contacts
       set enabled = false,
           revision = revision + 1
     where owner = p_owner
       and mxid = v_session.visitor_mxid
       and (v_block_all or agent = p_agent)
       and enabled
    returning id
  )
  select array_agg(id) into v_disabled_contacts from disabled;

  if v_disabled_contacts is not null and cardinality(v_disabled_contacts) > 0 then
    update atum_private.hermes_cap_outbox
       set revision = revision + 1
     where audience_type = 'guest' and audience_scope_id = any(v_disabled_contacts);
  end if;

  select m.mas_user, m.matrix_user into v_agent_mas_user, v_agent_mxid
    from atum.matrix_agents m
   where m.owner = p_owner and m.principal = p_agent and m.app_id is null
   limit 1;

  return jsonb_build_object(
    'session', jsonb_build_object(
      'id', v_session.id,
      'visitorMxid', v_session.visitor_mxid,
      'room', v_session.room,
      'state', v_session.state,
      'revision', v_session.revision,
      'revokedAt', v_session.revoked_at
    ),
    'room', v_session.room,
    'visitorMxid', v_session.visitor_mxid,
    'agentMasUser', v_agent_mas_user,
    'agentMxid', v_agent_mxid,
    'blockAllAssistants', v_block_all
  );
end $$;

create function atum.agent_stranger_unblock(
  p_owner uuid,
  p_agent uuid,
  p_session uuid
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_session atum_private.stranger_sessions;
  v_removed integer;
begin
  if p_owner is null or p_agent is null or p_session is null then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;
  if not exists (
    select 1 from atum_private.agent_runtime
     where owner = p_owner and agent = p_agent and runtime = 'hermes'
  ) then
    raise exception 'matrix_denied';
  end if;

  perform pg_advisory_xact_lock(
    hashtextextended('atum.stranger-session:' || p_session::text, 0)
  );

  select * into v_session
    from atum_private.stranger_sessions
   where id = p_session and owner = p_owner and agent = p_agent
     for update;
  if not found then
    raise exception 'matrix_not_found';
  end if;

  delete from atum_private.agent_stranger_blocks
   where owner = p_owner
     and visitor_principal = v_session.visitor_principal
     and (agent = p_agent or agent is null);
  get diagnostics v_removed = row_count;

  -- Intentionally does NOT auto-reopen old room (state stays 'blocked' until a new start).
  return jsonb_build_object(
    'unblocked', true,
    'removedCount', v_removed,
    'sessionId', v_session.id,
    'visitorMxid', v_session.visitor_mxid
  );
end $$;

create function atum.public_agent_start_context(
  p_caller uuid,
  p_handle text default null,
  p_agent_mxid text default null,
  p_intro_note text default null
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_caller_mxid text;
  v_caller_name text;
  v_target_agent uuid;
  v_target_owner uuid;
  v_agent_mas_user text;
  v_agent_mxid text;
  v_issuer text;
  v_assistant_name text;
  v_owner_mxid text;
  v_owner_name text;
  v_owner_room text;
  v_access atum_private.agent_public_access;
  v_guest atum_private.guest_contacts;
  v_existing atum_private.stranger_sessions;
  v_monthly_visitors integer;
  v_handle text := nullif(btrim(coalesce(p_handle, '')), '');
  v_intro text := nullif(btrim(coalesce(p_intro_note, '')), '');
  v_desired_state text;
begin
  if p_caller is null
     or ((v_handle is null) = (p_agent_mxid is null))
     or (v_handle is not null and (length(v_handle) > 64 or v_handle !~ '^[A-Za-z0-9_.-]{1,64}$'))
     or (p_agent_mxid is not null and p_agent_mxid !~ '^@agent-[0-9a-f]{20}:[A-Za-z0-9.-]{1,253}(:[0-9]{1,5})?$')
     or (v_intro is not null and length(v_intro) > 500) then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  if not exists (
    select 1 from atum.principals where id = p_caller and kind = 'human' and state = 'active'
  ) then
    raise exception 'matrix_denied';
  end if;

  select h.matrix_user into v_caller_mxid
    from atum_private.human_matrix_users h
   where h.principal = p_caller
     and h.issuer = 'https://auth.atumplatform.com/'
     and h.matrix_user ~ '^@[a-z0-9._=/-]{1,255}:atumplatform[.]com$'
     and h.matrix_user !~ '^@(agent|app)-'
   limit 1;
  if v_caller_mxid is null then
    raise exception 'matrix_denied';
  end if;
  v_caller_name := atum_private.guest_owner_display_name(p_caller, v_caller_mxid);

  if v_handle is not null then
    select m.principal, m.owner, m.mas_user, m.matrix_user, m.issuer,
           coalesce(nullif(btrim(s.display_name), ''), 'Atum')
      into v_target_agent, v_target_owner, v_agent_mas_user, v_agent_mxid, v_issuer, v_assistant_name
      from atum_private.aliases al
      join atum.matrix_agents m on m.principal = al.principal and m.app_id is null
      join atum.principals ap on ap.id = m.principal and ap.kind = 'agent' and ap.state = 'active'
      join atum.principals op on op.id = m.owner and op.kind = 'human' and op.state = 'active'
      join atum.assistants s on s.principal = m.principal and s.owner_principal = m.owner and s.status = 'active'
      join atum_private.agent_runtime rt on rt.owner = m.owner and rt.agent = m.principal and rt.runtime = 'hermes' and rt.state = 'active'
     where lower(al.handle) = lower(v_handle)
       and al.state = 'assigned'
       and m.issuer = 'https://auth.atumplatform.com/'
     limit 1;
  else
    select m.principal, m.owner, m.mas_user, m.matrix_user, m.issuer,
           coalesce(nullif(btrim(s.display_name), ''), 'Atum')
      into v_target_agent, v_target_owner, v_agent_mas_user, v_agent_mxid, v_issuer, v_assistant_name
      from atum.matrix_agents m
      join atum.principals ap on ap.id = m.principal and ap.kind = 'agent' and ap.state = 'active'
      join atum.principals op on op.id = m.owner and op.kind = 'human' and op.state = 'active'
      join atum.assistants s on s.principal = m.principal and s.owner_principal = m.owner and s.status = 'active'
      join atum_private.agent_runtime rt on rt.owner = m.owner and rt.agent = m.principal and rt.runtime = 'hermes' and rt.state = 'active'
     where m.matrix_user = p_agent_mxid
       and m.app_id is null
       and m.issuer = 'https://auth.atumplatform.com/'
     limit 1;
  end if;

  if v_target_agent is null then
    raise exception 'public_agent_unavailable' using errcode = '42501';
  end if;

  if v_target_owner = p_caller then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  -- Generic refusal on block (zero block oracle: identical to only_me / not found).
  if exists (
    select 1 from atum_private.agent_stranger_blocks b
     where b.owner = v_target_owner
       and (b.agent is null or b.agent = v_target_agent)
       and b.visitor_principal = p_caller
  ) then
    raise exception 'public_agent_unavailable' using errcode = '42501';
  end if;

  select h.matrix_user into v_owner_mxid
    from atum_private.human_matrix_users h
   where h.principal = v_target_owner and h.issuer = v_issuer
   limit 1;
  v_owner_name := atum_private.guest_owner_display_name(v_target_owner, v_owner_mxid);

  select cr.room_id into v_owner_room
    from atum_private.canonical_rooms cr
   where cr.owner = v_target_owner and cr.agent = v_target_agent
   limit 1;

  -- 1. Existing approved friend contact (Axis 1 inbound G1-1 support).
  select * into v_guest
    from atum_private.guest_contacts gc
   where gc.owner = v_target_owner
     and gc.agent = v_target_agent
     and gc.mxid = v_caller_mxid
     and gc.enabled = true
   limit 1;
  if found then
    return jsonb_build_object(
      'accessKind', 'friend',
      'issuer', v_issuer,
      'owner', v_target_owner,
      'agent', v_target_agent,
      'agentMasUser', v_agent_mas_user,
      'agentMxid', v_agent_mxid,
      'callerMxid', v_caller_mxid,
      'callerDisplayName', v_caller_name,
      'ownerMxid', v_owner_mxid,
      'ownerDisplayName', v_owner_name,
      'assistantDisplayName', v_assistant_name,
      'ownerRoom', v_owner_room,
      'audienceMode', 'friends',
      'desiredState', 'active',
      'existingRoom', v_guest.room,
      'existingSessionId', null,
      'publicGreeting', null
    );
  end if;

  select * into v_access
    from atum_private.agent_public_access a
   where a.agent = v_target_agent and a.owner = v_target_owner;

  if not found or v_access.audience_mode = 'only_me' then
    raise exception 'public_agent_unavailable' using errcode = '42501';
  end if;

  if v_access.audience_mode = 'friends' then
    raise exception 'friends_only' using errcode = '42501';
  end if;

  select * into v_existing
    from atum_private.stranger_sessions s
   where s.agent = v_target_agent and s.visitor_principal = p_caller;

  if found and v_existing.state in ('pending_approval', 'active', 'promoted_guest') then
    return jsonb_build_object(
      'accessKind', 'stranger',
      'issuer', v_issuer,
      'owner', v_target_owner,
      'agent', v_target_agent,
      'agentMasUser', v_agent_mas_user,
      'agentMxid', v_agent_mxid,
      'callerMxid', v_caller_mxid,
      'callerDisplayName', v_caller_name,
      'ownerMxid', v_owner_mxid,
      'ownerDisplayName', v_owner_name,
      'assistantDisplayName', v_assistant_name,
      'ownerRoom', v_owner_room,
      'audienceMode', v_access.audience_mode,
      'desiredState', v_existing.state,
      'existingRoom', v_existing.room,
      'existingSessionId', v_existing.id,
      'publicGreeting', v_access.public_greeting
    );
  end if;

  select count(distinct s.visitor_principal)::integer into v_monthly_visitors
    from atum_private.stranger_sessions s
   where s.agent = v_target_agent
     and s.created_at >= date_trunc('month', clock_timestamp() at time zone 'UTC');
  if v_monthly_visitors >= v_access.stranger_max_monthly_visitors then
    raise exception 'public_agent_visitor_cap' using errcode = 'PT429', detail = '3600';
  end if;

  v_desired_state := case
    when v_access.audience_mode = 'anyone_front_desk' and v_access.stranger_monthly_micro_usd > 0
      then 'active'
    else 'pending_approval'
  end;

  return jsonb_build_object(
    'accessKind', 'stranger',
    'issuer', v_issuer,
    'owner', v_target_owner,
    'agent', v_target_agent,
    'agentMasUser', v_agent_mas_user,
    'agentMxid', v_agent_mxid,
    'callerMxid', v_caller_mxid,
    'callerDisplayName', v_caller_name,
    'ownerMxid', v_owner_mxid,
    'ownerDisplayName', v_owner_name,
    'assistantDisplayName', v_assistant_name,
    'ownerRoom', v_owner_room,
    'audienceMode', v_access.audience_mode,
    'desiredState', v_desired_state,
    'existingRoom', null,
    'existingSessionId', null,
    'publicGreeting', v_access.public_greeting
  );
end $$;

create function atum.public_agent_start_bind(
  p_caller uuid,
  p_agent uuid,
  p_room text,
  p_intro_note text default null
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_caller_mxid text;
  v_owner uuid;
  v_issuer text;
  v_assistant_name text;
  v_owner_mxid text;
  v_owner_name text;
  v_access atum_private.agent_public_access;
  v_session atum_private.stranger_sessions;
  v_monthly_visitors integer;
  v_desired_state text;
  v_intro text := nullif(btrim(coalesce(p_intro_note, '')), '');
  v_created boolean := false;
begin
  if p_caller is null or p_agent is null
     or p_room is null or p_room !~ '^![^[:space:],]{1,255}:[^[:space:],]{1,255}$'
     or (v_intro is not null and length(v_intro) > 500) then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  if not exists (
    select 1 from atum.principals where id = p_caller and kind = 'human' and state = 'active'
  ) then
    raise exception 'matrix_denied';
  end if;

  select h.matrix_user into v_caller_mxid
    from atum_private.human_matrix_users h
   where h.principal = p_caller
     and h.issuer = 'https://auth.atumplatform.com/'
     and h.matrix_user ~ '^@[a-z0-9._=/-]{1,255}:atumplatform[.]com$'
     and h.matrix_user !~ '^@(agent|app)-'
   limit 1;
  if v_caller_mxid is null then
    raise exception 'matrix_denied';
  end if;

  perform pg_advisory_xact_lock(
    hashtextextended('atum.stranger-start:' || p_agent::text || ':' || p_caller::text, 0)
  );

  select m.owner, m.issuer, coalesce(nullif(btrim(s.display_name), ''), 'Atum')
    into v_owner, v_issuer, v_assistant_name
    from atum.matrix_agents m
    join atum.principals ap on ap.id = m.principal and ap.kind = 'agent' and ap.state = 'active'
    join atum.principals op on op.id = m.owner and op.kind = 'human' and op.state = 'active'
    join atum.assistants s on s.principal = m.principal and s.owner_principal = m.owner and s.status = 'active'
    join atum_private.agent_runtime rt on rt.owner = m.owner and rt.agent = m.principal and rt.runtime = 'hermes' and rt.state = 'active'
   where m.principal = p_agent and m.app_id is null and m.issuer = 'https://auth.atumplatform.com/'
   limit 1;
  if v_owner is null then
    raise exception 'public_agent_unavailable' using errcode = '42501';
  end if;
  if v_owner = p_caller then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  if exists (
    select 1 from atum_private.agent_stranger_blocks b
     where b.owner = v_owner
       and (b.agent is null or b.agent = p_agent)
       and b.visitor_principal = p_caller
  ) then
    raise exception 'public_agent_unavailable' using errcode = '42501';
  end if;

  select * into v_access
    from atum_private.agent_public_access a
   where a.agent = p_agent and a.owner = v_owner
     for share;
  if not found or v_access.audience_mode = 'only_me' then
    raise exception 'public_agent_unavailable' using errcode = '42501';
  end if;
  if v_access.audience_mode = 'friends' then
    raise exception 'friends_only' using errcode = '42501';
  end if;

  select h.matrix_user into v_owner_mxid
    from atum_private.human_matrix_users h
   where h.principal = v_owner and h.issuer = v_issuer
   limit 1;
  v_owner_name := atum_private.guest_owner_display_name(v_owner, v_owner_mxid);

  select * into v_session
    from atum_private.stranger_sessions s
   where s.agent = p_agent and s.visitor_principal = p_caller
     for update;

  if found and v_session.state in ('pending_approval', 'active', 'promoted_guest') then
    return jsonb_build_object(
      'sessionId', v_session.id,
      'room', v_session.room,
      'state', v_session.state,
      'revision', v_session.revision,
      'created', false,
      'attribution', jsonb_build_object(
        'ownerMxid', v_owner_mxid,
        'ownerDisplayName', v_owner_name,
        'assistantDisplayName', v_assistant_name,
        'kind', 'assistant'
      )
    );
  end if;

  select count(distinct s.visitor_principal)::integer into v_monthly_visitors
    from atum_private.stranger_sessions s
   where s.agent = p_agent
     and s.created_at >= date_trunc('month', clock_timestamp() at time zone 'UTC');
  if v_monthly_visitors >= v_access.stranger_max_monthly_visitors then
    raise exception 'public_agent_visitor_cap' using errcode = 'PT429', detail = '3600';
  end if;

  v_desired_state := case
    when v_access.audience_mode = 'anyone_front_desk' and v_access.stranger_monthly_micro_usd > 0
      then 'active'
    else 'pending_approval'
  end;

  if v_session.id is not null then
    update atum_private.stranger_sessions
       set visitor_mxid = v_caller_mxid,
           room = p_room,
           state = v_desired_state,
           intro_note = v_intro,
           daily_turns_limit = v_access.stranger_daily_turns,
           revision = revision + 1,
           revoked_at = null,
           last_activity_at = clock_timestamp()
     where id = v_session.id
    returning * into v_session;
    v_created := true;
  else
    insert into atum_private.stranger_sessions (
      owner, agent, visitor_principal, visitor_mxid, room,
      state, intro_note, daily_turns_limit
    ) values (
      v_owner, p_agent, p_caller, v_caller_mxid, p_room,
      v_desired_state, v_intro, v_access.stranger_daily_turns
    )
    returning * into v_session;
    v_created := true;
  end if;

  return jsonb_build_object(
    'sessionId', v_session.id,
    'room', v_session.room,
    'state', v_session.state,
    'revision', v_session.revision,
    'created', v_created,
    'attribution', jsonb_build_object(
      'ownerMxid', v_owner_mxid,
      'ownerDisplayName', v_owner_name,
      'assistantDisplayName', v_assistant_name,
      'kind', 'assistant'
    )
  );
end $$;

-- 6. Axis 2 Hardening: peer_bot_room_update (G2-5), fundingReady (G2-3), peerOwnerDisplayName (G2-5).
create function atum.peer_bot_funding_status(p_owner uuid)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if p_owner is null then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;
  if not exists (
    select 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active'
  ) then
    raise exception 'matrix_denied';
  end if;
  return jsonb_build_object(
    'fundingReady', atum_private.owner_chat_key_funding_ready(p_owner)
  );
end $$;

create or replace function atum.peer_bot_room_list(p_owner uuid, p_agent uuid)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_funding_ready boolean;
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

  v_funding_ready := atum_private.owner_chat_key_funding_ready(p_owner);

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
          'peerOwnerDisplayName', atum_private.guest_owner_display_name(
            case when r.initiator_owner = p_owner then r.peer_owner else r.initiator_owner end,
            case when r.initiator_owner = p_owner then r.peer_mxid else r.initiator_mxid end
          ),
          'peerAgentMxid', case when r.initiator_owner = p_owner then r.peer_agent_mxid else r.initiator_agent_mxid end,
          'fundingReady', v_funding_ready,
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

create or replace function atum.peer_bot_propose_context(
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
  v_funding_ready boolean;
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

  v_funding_ready := atum_private.owner_chat_key_funding_ready(p_owner);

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
        'peerOwnerDisplayName', atum_private.guest_owner_display_name(v_peer_owner, p_peer_owner_mxid),
        'peerAgent', v_existing.peer_agent,
        'peerAgentMxid', v_existing.peer_agent_mxid,
        'fundingReady', v_funding_ready,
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
          'peerOwnerDisplayName', atum_private.guest_owner_display_name(v_existing.peer_owner, v_existing.peer_mxid),
          'peerAgentMxid', v_existing.peer_agent_mxid,
          'myScope', v_existing.initiator_scope,
          'fundingReady', v_funding_ready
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
    'peerOwnerDisplayName', atum_private.guest_owner_display_name(v_peer_owner, p_peer_owner_mxid),
    'peerAgent', v_peer_agent.principal,
    'peerAgentMxid', v_peer_agent.matrix_user,
    'fundingReady', v_funding_ready,
    'existingProposal', null
  );
end $$;

create or replace function atum.peer_bot_room_propose(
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
    'peerOwnerDisplayName', atum_private.guest_owner_display_name(v_row.peer_owner, v_row.peer_mxid),
    'peerAgentMxid', v_row.peer_agent_mxid,
    'myScope', v_row.initiator_scope,
    'fundingReady', atum_private.owner_chat_key_funding_ready(p_owner)
  );
exception
  when unique_violation then
    raise exception 'matrix_conflict' using errcode = '23505';
end $$;

create or replace function atum.peer_bot_room_accept(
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
  v_funding_ready boolean;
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

  v_funding_ready := atum_private.owner_chat_key_funding_ready(p_owner);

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
      'peerOwnerDisplayName', atum_private.guest_owner_display_name(v_row.initiator_owner, v_row.initiator_mxid),
      'peerAgentMxid', v_row.initiator_agent_mxid,
      'myScope', v_row.peer_scope,
      'fundingReady', v_funding_ready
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
    'peerOwnerDisplayName', atum_private.guest_owner_display_name(v_row.initiator_owner, v_row.initiator_mxid),
    'peerAgentMxid', v_row.initiator_agent_mxid,
    'myScope', v_row.peer_scope,
    'fundingReady', v_funding_ready
  );
end $$;

create function atum.peer_bot_room_update(
  p_owner uuid,
  p_agent uuid,
  p_room text,
  p_daily_turns integer default null,
  p_scope text default null,
  p_clear_scope boolean default false
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_row atum_private.peer_bot_rooms;
  v_is_initiator boolean;
  v_scope text := nullif(btrim(coalesce(p_scope, '')), '');
  v_new_turns integer;
  v_new_scope text;
begin
  if p_owner is null or p_agent is null
     or p_room is null or p_room !~ '^![^[:space:],]{1,255}:[^[:space:],]{1,255}$'
     or (p_daily_turns is null and p_scope is null and not coalesce(p_clear_scope, false))
     or (p_daily_turns is not null and p_daily_turns not between 1 and 200)
     or (v_scope is not null and length(v_scope) > 2000) then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  if not exists (
    select 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active'
  ) or not exists (
    select 1 from atum.principals where id = p_agent and kind = 'agent' and state = 'active'
  ) or not exists (
    select 1 from atum.assistants where owner_principal = p_owner and principal = p_agent and status = 'active'
  ) or not exists (
    select 1 from atum_private.agent_runtime
     where owner = p_owner and agent = p_agent and runtime = 'hermes' and state = 'active'
  ) then
    raise exception 'matrix_denied';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('atum.peer-bot-room:' || p_room, 0));

  select * into v_row from atum_private.peer_bot_rooms where room = p_room for update;
  if not found or v_row.initiator_state = 'revoked' or v_row.peer_state = 'revoked' then
    raise exception 'matrix_denied';
  end if;

  if v_row.initiator_owner = p_owner and v_row.initiator_agent = p_agent and v_row.initiator_state = 'active' then
    v_is_initiator := true;
    v_new_turns := coalesce(p_daily_turns, v_row.initiator_daily_turns);
    v_new_scope := case
      when coalesce(p_clear_scope, false) then null
      when p_scope is not null then v_scope
      else v_row.initiator_scope
    end;
    update atum_private.peer_bot_rooms
       set initiator_daily_turns = v_new_turns,
           initiator_scope = v_new_scope,
           revision = revision + 1
     where room = p_room
    returning * into v_row;
  elsif v_row.peer_owner = p_owner and v_row.peer_agent = p_agent and v_row.peer_state = 'active' then
    v_is_initiator := false;
    v_new_turns := coalesce(p_daily_turns, v_row.peer_daily_turns);
    v_new_scope := case
      when coalesce(p_clear_scope, false) then null
      when p_scope is not null then v_scope
      else v_row.peer_scope
    end;
    update atum_private.peer_bot_rooms
       set peer_daily_turns = v_new_turns,
           peer_scope = v_new_scope,
           revision = revision + 1
     where room = p_room
    returning * into v_row;
  else
    raise exception 'matrix_denied';
  end if;

  insert into atum_private.matrix_group_room_policies(owner, room, daily_turns)
  values (p_owner, p_room, v_new_turns)
  on conflict (owner, room) do update set daily_turns = excluded.daily_turns;

  return jsonb_build_object(
    'room', v_row.room,
    'role', case when v_is_initiator then 'initiator' else 'peer' end,
    'state', case
      when v_row.initiator_state = 'active' and v_row.peer_state = 'active' then 'active'
      else 'pending_peer'
    end,
    'revision', v_row.revision,
    'dailyTurns', v_new_turns,
    'myDailyTurns', v_new_turns,
    'maxDepth', v_row.max_depth,
    'myState', case when v_is_initiator then v_row.initiator_state else v_row.peer_state end,
    'peerState', case when v_is_initiator then v_row.peer_state else v_row.initiator_state end,
    'peerOwnerMxid', case when v_is_initiator then v_row.peer_mxid else v_row.initiator_mxid end,
    'peerOwnerDisplayName', atum_private.guest_owner_display_name(
      case when v_is_initiator then v_row.peer_owner else v_row.initiator_owner end,
      case when v_is_initiator then v_row.peer_mxid else v_row.initiator_mxid end
    ),
    'peerAgentMxid', case when v_is_initiator then v_row.peer_agent_mxid else v_row.initiator_agent_mxid end,
    'myScope', v_new_scope,
    'fundingReady', atum_private.owner_chat_key_funding_ready(p_owner)
  );
end $$;

-- 7. Attribution extension: resolve active/pending stranger_sessions with kind='assistant'.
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
        or exists (
          select 1 from atum_private.stranger_sessions ss
           where ss.owner = a.owner
             and ss.agent = a.principal
             and ss.visitor_principal = p_caller
             and ss.state in ('pending_approval', 'active')
        )
      )
  );
end $$;

-- 8. Operator Synapse exports (atum_ratelimit_preparer only; matching 0600).
create function atum.invite_guard_agent_policies() returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select coalesce(
    jsonb_object_agg(
      a.matrix_user,
      case
        when apa.audience_mode in ('anyone_requests', 'anyone_front_desk') then 'anyone'
        when apa.audience_mode = 'friends' then 'friends'
        else 'only_me'
      end
      order by a.matrix_user
    ),
    '{}'::jsonb
  )
  from atum.matrix_agents a
  join atum_private.agent_public_access apa on apa.agent = a.principal and apa.owner = a.owner
  join atum.principals participant on participant.id = a.principal
  where a.issuer = 'https://auth.atumplatform.com/'
    and a.matrix_user ~ '^@agent-[0-9a-f]{20}:atumplatform[.]com$'
    and a.app_id is null
    and participant.kind = 'agent' and participant.state = 'active'
    and not exists (select 1 from atum.assistants s
      where s.principal = a.principal and s.status = 'retired')
    and exists (select 1 from atum.principals p
      where p.id = a.owner and p.kind = 'human' and p.state = 'active')
    and apa.audience_mode <> 'only_me'
$$;

create function atum.directory_public_agents() returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select coalesce(
    jsonb_agg(a.matrix_user order by a.matrix_user),
    '[]'::jsonb
  )
  from atum.matrix_agents a
  join atum_private.agent_public_access apa on apa.agent = a.principal and apa.owner = a.owner
  join atum.principals participant on participant.id = a.principal
  where a.issuer = 'https://auth.atumplatform.com/'
    and a.matrix_user ~ '^@agent-[0-9a-f]{20}:atumplatform[.]com$'
    and a.app_id is null
    and participant.kind = 'agent' and participant.state = 'active'
    and not exists (select 1 from atum.assistants s
      where s.principal = a.principal and s.status = 'retired')
    and exists (select 1 from atum.principals p
      where p.id = a.owner and p.kind = 'human' and p.state = 'active')
    and apa.public_discoverable = true
    and apa.audience_mode <> 'only_me'
$$;

create function atum.invite_guard_stranger_rooms() returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select coalesce(
    jsonb_object_agg(
      ss.room,
      jsonb_build_object('agent', a.matrix_user, 'visitor', ss.visitor_mxid)
      order by ss.room
    ),
    '{}'::jsonb
  )
  from atum_private.stranger_sessions ss
  join atum_private.agent_public_access apa on apa.agent = ss.agent and apa.owner = ss.owner
  join atum.matrix_agents a on a.principal = ss.agent and a.owner = ss.owner
  join atum.principals participant on participant.id = a.principal
  where a.issuer = 'https://auth.atumplatform.com/'
    and a.matrix_user ~ '^@agent-[0-9a-f]{20}:atumplatform[.]com$'
    and a.app_id is null
    and participant.kind = 'agent' and participant.state = 'active'
    and not exists (select 1 from atum.assistants s
      where s.principal = a.principal and s.status = 'retired')
    and exists (select 1 from atum.principals p
      where p.id = a.owner and p.kind = 'human' and p.state = 'active')
    and ss.state in ('pending_approval', 'active')
    and apa.audience_mode in ('anyone_requests', 'anyone_front_desk')
    and not exists (
      select 1 from atum_private.agent_stranger_blocks b
       where b.owner = ss.owner
         and (b.agent is null or b.agent = ss.agent)
         and b.visitor_principal = ss.visitor_principal
    )
$$;

revoke all on function
  atum.invite_guard_agent_policies(),
  atum.directory_public_agents(),
  atum.invite_guard_stranger_rooms()
from public, anon, authenticated, service_role;
grant execute on function
  atum.invite_guard_agent_policies(),
  atum.directory_public_agents(),
  atum.invite_guard_stranger_rooms()
to atum_ratelimit_preparer;

-- 9. G2-2: Assistant retirement cleanup trigger.
-- Auto-revokes open peer_bot_rooms, disables guest_contacts, resets agent_public_access
-- to 'only_me', and pauses active/pending stranger_sessions when an assistant retires.
-- During account deletion (owner principal state = 'deleting'), leaves peer_bot_consent_events
-- untouched so 0605's account_deletion_erase_principal owns the redaction cleanly.
create function atum_private.assistant_retire_bot_access() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_deleting boolean;
  v_room record;
  v_disabled_contacts uuid[];
begin
  if new.principal is null or new.owner_principal is null then
    return new;
  end if;
  if exists (select 1 from atum.principals o where o.id = new.owner_principal and o.kind = 'organization') then
    return new;
  end if;

  select exists (
    select 1 from atum.principals o where o.id = new.owner_principal and o.state = 'deleting'
  ) into v_deleting;

  -- Disable enabled guest_contacts and wake billing outbox.
  with disabled as (
    update atum_private.guest_contacts
       set enabled = false,
           revision = revision + 1
     where agent = new.principal and enabled
    returning id
  )
  select array_agg(id) into v_disabled_contacts from disabled;

  if v_disabled_contacts is not null and cardinality(v_disabled_contacts) > 0 then
    update atum_private.hermes_cap_outbox
       set revision = revision + 1
     where audience_type = 'guest' and audience_scope_id = any(v_disabled_contacts);
  end if;

  -- Reset agent_public_access to only_me and always wake stranger_pool outbox.
  update atum_private.agent_public_access
     set audience_mode = 'only_me',
         public_discoverable = false,
         revision = revision + 1,
         updated_at = clock_timestamp()
   where agent = new.principal
     and (audience_mode <> 'only_me' or public_discoverable);
  update atum_private.hermes_cap_outbox
     set revision = revision + 1
   where audience_type = 'stranger_pool' and audience_scope_id = new.principal;

  -- Revoke active/pending stranger_sessions.
  update atum_private.stranger_sessions
     set state = 'paused',
         revision = revision + 1,
         revoked_at = coalesce(revoked_at, clock_timestamp())
   where agent = new.principal
     and state in ('pending_approval', 'active');

  -- Auto-revoke open peer_bot_rooms (for ordinary retirement; account deletion is handled in S10 erasure).
  if not v_deleting then
    for v_room in
      update atum_private.peer_bot_rooms
         set initiator_state = case when initiator_agent = new.principal then 'revoked' else initiator_state end,
             peer_state = case
               when peer_agent = new.principal
                 or (peer_agent is null and requested_peer_agent = new.principal)
                 then 'revoked'
               else peer_state
             end,
             revoked_at = coalesce(revoked_at, clock_timestamp()),
             revoked_by = coalesce(revoked_by, new.owner_principal),
             revision = revision + 1
       where (initiator_agent = new.principal and initiator_state <> 'revoked')
          or (peer_agent = new.principal and peer_state <> 'revoked')
          or (peer_agent is null and requested_peer_agent = new.principal and peer_state = 'pending')
      returning room, revision
    loop
      insert into atum_private.peer_bot_consent_events(room, actor_owner, action, revision)
      values (v_room.room, new.owner_principal, 'revoke', v_room.revision);
    end loop;
  end if;

  return new;
end $$;

revoke all on function atum_private.assistant_retire_bot_access()
  from public, anon, authenticated, service_role;

create trigger assistant_retire_bot_access
  after update of status on atum.assistants
  for each row when (new.status = 'retired' and old.status is distinct from 'retired')
  execute function atum_private.assistant_retire_bot_access();

-- 10. G2-1: Extend 0573/0605 account deletion erasure for stranger tables.
-- 0605 already revokes/redacts peer_bot_rooms without bypassing immutable peer_bot_consent_events.
do $erasure$
declare
  body text;
  marker text := 'delete from atum_private.guest_contacts where owner=p;';
  addition text := E'\n update atum_private.hermes_cap_outbox o set revision=o.revision+1\n'
    || E'  from atum_private.guest_contacts c\n'
    || E'  where o.audience_type=''guest'' and o.audience_scope_id=c.id\n'
    || E'    and (c.mxid in (select h.matrix_user from atum_private.human_matrix_users h where h.principal=p)\n'
    || E'      or c.mxid in (select ss.visitor_mxid from atum_private.stranger_sessions ss where ss.visitor_principal=p));\n'
    || E' delete from atum_private.guest_events e using atum_private.guest_contacts c\n'
    || E'  where e.contact=c.id\n'
    || E'    and (c.mxid in (select h.matrix_user from atum_private.human_matrix_users h where h.principal=p)\n'
    || E'      or c.mxid in (select ss.visitor_mxid from atum_private.stranger_sessions ss where ss.visitor_principal=p));\n'
    || E' delete from atum_private.guest_declines d\n'
    || E'  where d.sender in (select h.matrix_user from atum_private.human_matrix_users h where h.principal=p)\n'
    || E'     or d.sender in (select ss.visitor_mxid from atum_private.stranger_sessions ss where ss.visitor_principal=p);\n'
    || E' delete from atum_private.guest_contacts c\n'
    || E'  where c.mxid in (select h.matrix_user from atum_private.human_matrix_users h where h.principal=p)\n'
    || E'     or c.mxid in (select ss.visitor_mxid from atum_private.stranger_sessions ss where ss.visitor_principal=p);\n'
    || E' delete from atum_private.stranger_events e using atum_private.stranger_sessions ss\n'
    || E'  where e.session=ss.id and (ss.owner=p or ss.visitor_principal=p or ss.agent=any(s.agents));\n'
    || E' delete from atum_private.stranger_events where agent=any(s.agents);\n'
    || E' delete from atum_private.stranger_sessions where owner=p or visitor_principal=p or agent=any(s.agents);\n'
    || E' delete from atum_private.agent_stranger_blocks where owner=p or visitor_principal=p or agent=any(s.agents);\n'
    || E' delete from atum_private.agent_public_access where owner=p or agent=any(s.agents);\n'
    || E' delete from atum.rate_limits where bucket=''public-agent-start:''||p::text;';
begin
  body := pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure);
  if length(body) - length(replace(body, marker, '')) <> length(marker) then
    raise exception '0610 account deletion erasure predecessor drift';
  end if;
  execute replace(body, marker, marker || addition);
end $erasure$;

-- 11. Explicit role grants (zero anon/authenticated access).
revoke all on function
  atum.stranger_usage_ceiling(uuid, uuid, text),
  atum.stranger_turn_admit(uuid, uuid, text, text, text),
  atum.stranger_turn_check(uuid, uuid, text, text, bigint),
  atum.stranger_turn_complete(uuid, uuid, text, text, bigint, text, text, jsonb),
  atum.agent_public_access_read(uuid, uuid),
  atum.agent_public_access_write(uuid, uuid, bigint, jsonb),
  atum.agent_strangers_list(uuid, uuid),
  atum.agent_stranger_approve(uuid, uuid, uuid, boolean, bigint),
  atum.agent_stranger_block(uuid, uuid, uuid, boolean),
  atum.agent_stranger_unblock(uuid, uuid, uuid),
  atum.public_agent_start_context(uuid, text, text, text),
  atum.public_agent_start_bind(uuid, uuid, text, text),
  atum.peer_bot_funding_status(uuid),
  atum.peer_bot_room_update(uuid, uuid, text, integer, text, boolean)
from public, anon, authenticated;

grant execute on function
  atum.stranger_usage_ceiling(uuid, uuid, text),
  atum.stranger_turn_admit(uuid, uuid, text, text, text),
  atum.stranger_turn_check(uuid, uuid, text, text, bigint),
  atum.stranger_turn_complete(uuid, uuid, text, text, bigint, text, text, jsonb),
  atum.agent_public_access_read(uuid, uuid),
  atum.agent_public_access_write(uuid, uuid, bigint, jsonb),
  atum.agent_strangers_list(uuid, uuid),
  atum.agent_stranger_approve(uuid, uuid, uuid, boolean, bigint),
  atum.agent_stranger_block(uuid, uuid, uuid, boolean),
  atum.agent_stranger_unblock(uuid, uuid, uuid),
  atum.public_agent_start_context(uuid, text, text, text),
  atum.public_agent_start_bind(uuid, uuid, text, text),
  atum.peer_bot_funding_status(uuid),
  atum.peer_bot_room_update(uuid, uuid, text, integer, text, boolean)
to service_role;

-- Match deploy/gateway/billing-login.sql without rollout gap when billing role exists.
do $$ begin
  if exists(select 1 from pg_roles where rolname = 'atum_gateway_billing') then
    grant execute on function
      atum.stranger_usage_ceiling(uuid, uuid, text),
      atum.stranger_turn_admit(uuid, uuid, text, text, text),
      atum.stranger_turn_check(uuid, uuid, text, text, bigint),
      atum.stranger_turn_complete(uuid, uuid, text, text, bigint, text, text, jsonb)
    to atum_gateway_billing;

    grant select on table atum_private.agent_public_access to atum_gateway_billing;
    drop policy if exists atum_gateway_billing_select on atum_private.agent_public_access;
    create policy atum_gateway_billing_select on atum_private.agent_public_access for select to atum_gateway_billing using (true);

    grant select, insert on table atum_private.stranger_key_months to atum_gateway_billing;
    drop policy if exists atum_gateway_billing_select on atum_private.stranger_key_months;
    create policy atum_gateway_billing_select on atum_private.stranger_key_months for select to atum_gateway_billing using (true);
    drop policy if exists atum_gateway_billing_insert on atum_private.stranger_key_months;
    create policy atum_gateway_billing_insert on atum_private.stranger_key_months for insert to atum_gateway_billing with check (true);
  end if;
end $$;

notify pgrst, 'reload schema';
commit;
