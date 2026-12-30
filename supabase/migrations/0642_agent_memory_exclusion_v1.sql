-- REQ-AGENT-INCOGNITO-01 — Per-chat memory exclusion authority (Wave P1, Migration 0642).
-- Implements Plan Rev 3 + §16 Final Adjudication:
--   §4.1 Tables, strict server-owned columns, RLS, least-privilege ACLs, RPCs
--   §4.2 Rule 2: 0259 brain_memory_control revision bump + pg_notify in same transaction
--   §4.3 Durable purge obligation with preserved sink_epoch
--   §5.1 Two-phase OFF cut (resuming is NOT protected; boundary establishes cut)
--   §7.3 + §16 Binding Amendment #4: Registered effects, serialized one-time claim vs
--        cancellation, permit expiry refuses new publication ONLY (no timer-only closure)
--   §9.3 Eligibility querying agent_runtime_placements directly (excluding company rooms)
--   §9.4 Per-room capability bound to live runtime (owner, agent, room, generation, computer, incarnation)
--   §10  S10 account erasure integration (appended after 0641 work_phone_erase_principal)
--   §16 Binding Amendment #1: Same-read MVCC snapshot of 0259 revision + purge debt in chat_memory_gate
--
-- Client-Trust Invariant: ALL tables live in atum_private with RLS enabled and zero grants to
-- public/anon/authenticated/service_role/worker roles. All mutations occur exclusively through
-- SECURITY DEFINER RPCs with fixed search_path and server-derived timestamps/revisions/status.
begin;

-- ── 1. Private authority tables ──────────────────────────────────────────────

create table atum_private.chat_memory_owner (
  owner uuid primary key references atum.principals(id), -- no cascade: S10 erasure owns cleanup
  revision bigint not null default 0 check (revision between 0 and 9007199254740991),
  updated_at timestamptz not null default clock_timestamp()
);

create table atum_private.chat_memory_room (
  owner uuid not null references atum.principals(id), -- no cascade
  room_id text not null check (room_id ~ '^![!-9;-~]{1,255}:[!-~]{1,255}$'),
  state text not null check (state in ('excluded', 'resuming', 'included')),
  generation bigint not null check (generation between 1 and 9007199254740991),
  resume_token text check (resume_token is null or length(resume_token) between 1 and 2048),
  resume_position bigint check (resume_position is null or resume_position between 0 and 9007199254740991),
  resumed_at timestamptz,
  purge_due bigint check (purge_due is null or purge_due between 1 and 9007199254740991),
  purged bigint check (purged is null or purged between 1 and 9007199254740991),
  sink_epoch bigint check (sink_epoch is null or sink_epoch between 0 and 9007199254740991),
  last_request_id uuid,
  last_request_excluded boolean,
  last_request_result jsonb,
  updated_at timestamptz not null default clock_timestamp(),
  primary key (owner, room_id),
  check (
    (state = 'included' and resume_token is not null and resume_position is not null and resumed_at is not null)
    or (state in ('excluded', 'resuming') and resume_token is null and resume_position is null and resumed_at is null)
  ),
  check (purged is null or (sink_epoch is not null and purge_due is not null and purged <= purge_due)),
  check (
    (last_request_id is null and last_request_excluded is null and last_request_result is null)
    or (last_request_id is not null and last_request_excluded is not null and last_request_result is not null)
  )
);

create index chat_memory_room_purge_owed_idx
  on atum_private.chat_memory_room (owner)
  where purge_due is not null and (purged is null or purge_due > purged);

create table atum_private.chat_memory_effect (
  effect_id uuid primary key default gen_random_uuid(),
  owner uuid not null references atum.principals(id), -- no cascade
  room_id text not null check (room_id ~ '^![!-9;-~]{1,255}:[!-~]{1,255}$'),
  kind text not null check (kind in ('memory', 'skill', 'inbox', 'note')),
  state text not null default 'open' check (state in ('open', 'claimed', 'closed')),
  commit_by timestamptz not null,
  opened_at timestamptz not null default clock_timestamp(),
  claimed_at timestamptz,
  claimed_by text check (claimed_by is null or length(claimed_by) between 1 and 256),
  closed_at timestamptz,
  outcome text check (outcome is null or outcome in (
    'committed', 'failed', 'refused', 'aborted', 'cancelled', 'terminated'
  )),
  check (
    (state = 'open' and claimed_at is null and claimed_by is null and closed_at is null and outcome is null)
    or (state = 'claimed' and claimed_at is not null and claimed_by is not null and closed_at is null and outcome is null)
    or (state = 'closed' and closed_at is not null and outcome is not null)
  ),
  -- §16 Binding Amendment #4: only GBrain 'note' effects use the gate claim/pre-claim-cancel
  -- protocol; a claimed write can NEVER be closed as cancelled, and non-note local effects
  -- (memory, skill, inbox) must remain open until terminal result or verified termination.
  check (claimed_at is null or kind = 'note'),
  check (outcome <> 'cancelled' or (kind = 'note' and claimed_at is null))
);

create index chat_memory_effect_open_idx
  on atum_private.chat_memory_effect (owner, room_id)
  where closed_at is null;

create table atum_private.chat_memory_capability (
  owner uuid not null references atum.principals(id), -- no cascade
  agent uuid not null references atum.principals(id), -- no cascade
  room_id text not null check (room_id ~ '^![!-9;-~]{1,255}:[!-~]{1,255}$'),
  binding_generation bigint not null check (binding_generation between 1 and 9007199254740991),
  computer uuid not null,
  incarnation text not null check (length(incarnation) between 1 and 128),
  observed_at timestamptz not null default clock_timestamp(),
  primary key (owner, agent)
);

create index chat_memory_capability_owner_room_idx
  on atum_private.chat_memory_capability (owner, room_id);

alter table atum_private.chat_memory_owner enable row level security;
alter table atum_private.chat_memory_room enable row level security;
alter table atum_private.chat_memory_effect enable row level security;
alter table atum_private.chat_memory_capability enable row level security;

revoke all on
  atum_private.chat_memory_owner,
  atum_private.chat_memory_room,
  atum_private.chat_memory_effect,
  atum_private.chat_memory_capability
from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress, atum_ratelimit_preparer;

-- ── 2. Internal helpers (atum_private.*) ─────────────────────────────────────

create function atum_private.chat_memory_room_id_valid(p_room_id text) returns boolean
language sql immutable set search_path = pg_catalog, pg_temp as $$
  select p_room_id is not null and p_room_id ~ '^![!-9;-~]{1,255}:[!-~]{1,255}$'
$$;

create function atum_private.chat_memory_epoch_ms(p_ts timestamptz) returns bigint
language sql immutable set search_path = pg_catalog, pg_temp as $$
  select case
    when p_ts is null then null
    else floor(extract(epoch from p_ts) * 1000)::bigint
  end
$$;

-- §9.3 Eligibility queries agent_runtime_placements directly (never matrix_agents_projection)
-- and excludes company Chief-of-Staff, channel, conversation, and project rooms.
create function atum_private.chat_memory_eligibility(p_owner uuid, p_room_id text) returns jsonb
language plpgsql stable set search_path = pg_catalog, pg_temp as $$
declare
  v_agent uuid;
begin
  if exists (select 1 from atum_private.company_private_cos_bindings b where b.room = p_room_id) then
    return jsonb_build_object('eligible', false, 'ineligibleReason', 'company_cos_room');
  end if;

  if exists (select 1 from atum_private.company_channel_rooms r where r.room = p_room_id)
     or exists (select 1 from atum_private.company_conversation_rooms r where r.room = p_room_id)
     or exists (select 1 from atum_private.company_project_rooms r where r.room = p_room_id) then
    return jsonb_build_object('eligible', false, 'ineligibleReason', 'company_room');
  end if;

  select p.agent
  into v_agent
  from atum_private.agent_runtime_placements p
  where p.owner = p_owner
    and p.room_id = p_room_id
    and p.state <> 'revoked'
    and exists (
      select 1 from atum.principals ap
      where ap.id = p.agent and ap.kind = 'agent' and ap.state = 'active'
    )
    and exists (
      select 1 from atum.assistants ast
      where ast.principal = p.agent and ast.owner_principal = p_owner and ast.status = 'active'
    )
    and exists (
      select 1 from atum.matrix_agents ma
      where ma.owner = p_owner and ma.principal = p.agent and ma.app_id is null
    )
  order by p.created_at asc, p.agent asc
  limit 1;

  if v_agent is null then
    return jsonb_build_object('eligible', false, 'ineligibleReason', 'no_verified_binding');
  end if;

  return jsonb_build_object('eligible', true, 'agent', v_agent);
end $$;

-- §9.4 Per-room capability is true ONLY when the stored observation matches the room's
-- CURRENT placement, live Hermes runtime binding, AND registered host incarnation
-- (matching 0455_agent_runtime_fence.sql:317).
create function atum_private.chat_memory_capability_enforced(p_owner uuid, p_room_id text) returns boolean
language sql stable set search_path = pg_catalog, pg_temp as $$
  select exists (
    select 1
    from atum_private.agent_runtime_placements p
    join atum_private.agent_runtime r
      on r.agent = p.agent
     and r.owner = p.owner
    join atum_private.agent_runtime_hosts h
      on h.computer = r.computer
     and h.incarnation = r.incarnation
    join atum_private.chat_memory_capability c
      on c.owner = p.owner
     and c.agent = p.agent
    where p.owner = p_owner
      and p.room_id = p_room_id
      and p.state <> 'revoked'
      and r.runtime = 'hermes'
      and r.state = 'active'
      and r.generation >= 1
      and r.computer is not null
      and r.incarnation is not null
      and c.room_id = p_room_id
      and c.binding_generation = r.generation
      and c.computer = r.computer
      and c.incarnation = r.incarnation::text
      and exists (
        select 1 from atum.principals ap
        where ap.id = p.agent and ap.kind = 'agent' and ap.state = 'active'
      )
      and exists (
        select 1 from atum.assistants ast
        where ast.principal = p.agent and ast.owner_principal = p_owner and ast.status = 'active'
      )
      and exists (
        select 1 from atum.matrix_agents ma
        where ma.owner = p_owner and ma.principal = p.agent and ma.app_id is null
      )
      and not exists (
        select 1 from atum_private.company_private_cos_bindings b where b.room = p_room_id
      )
  )
$$;

-- §4.2 Rule 2: increment owner's 0259 brain_memory_control revision in the same transaction
-- and notify on the existing channel with the existing payload. Terminal 'forgotten' untouched.
-- Lock order: callers hold chat-memory owner lock (642) BEFORE this acquires 0259 lock (259).
create function atum_private.chat_memory_bump_0259(p_owner uuid) returns bigint
language plpgsql set search_path = pg_catalog, pg_temp as $$
declare
  v_rev bigint;
begin
  perform pg_advisory_xact_lock(hashtextextended(p_owner::text, 259));
  update atum_private.brain_memory_control
     set revision = revision + 1,
         updated_at = clock_timestamp()
   where owner = p_owner
     and state <> 'forgotten'
  returning revision into v_rev;

  if found then
    perform pg_notify(
      'atum_brain_memory_control',
      jsonb_build_object('owner', p_owner, 'revision', v_rev)::text
    );
  end if;

  return v_rev;
end $$;

-- §9.1 canonical Room JSON projection (strictly matches ChatMemoryRoomSchema).
create function atum_private.chat_memory_room_json(
  p_owner uuid,
  p_room_id text,
  p_row atum_private.chat_memory_room
) returns jsonb
language plpgsql stable set search_path = pg_catalog, pg_temp as $$
declare
  v_elig jsonb;
  v_eligible boolean;
  v_enforced boolean;
  v_state text;
  v_gen bigint;
  v_enforcement text;
  v_kb text;
  v_has_open_effect boolean;
  v_out jsonb;
begin
  v_elig := atum_private.chat_memory_eligibility(p_owner, p_room_id);
  v_eligible := (v_elig->>'eligible')::boolean;
  v_enforced := case
    when v_eligible then atum_private.chat_memory_capability_enforced(p_owner, p_room_id)
    else false
  end;

  if p_row.room_id is null then
    v_state := 'included';
    v_gen := 0;
    v_enforcement := 'confirmed';
    v_kb := 'none';
  else
    v_state := p_row.state;
    v_gen := p_row.generation;

    -- §7.3 + §16 Binding Amendment #4: ON stays 'applying' while ANY effect for this room
    -- has closed_at IS NULL — regardless of commit_by (never confirmed by timer alone).
    if v_state = 'excluded' then
      select exists (
        select 1
        from atum_private.chat_memory_effect e
        where e.owner = p_owner
          and e.room_id = p_room_id
          and e.closed_at is null
      ) into v_has_open_effect;
      v_enforcement := case when v_has_open_effect then 'applying' else 'confirmed' end;
    else
      v_enforcement := 'confirmed';
    end if;

    if p_row.purge_due is null then
      v_kb := 'none';
    elsif p_row.purge_due > coalesce(p_row.purged, 0) then
      v_kb := 'reconciling';
    else
      v_kb := 'purged';
    end if;
  end if;

  v_out := jsonb_build_object(
    'roomId', p_room_id,
    'eligible', v_eligible,
    'capability', jsonb_build_object('enforced', v_enforced),
    'state', v_state,
    'generation', v_gen,
    'enforcement', v_enforcement,
    'knowledgeBase', v_kb
  );

  if not v_eligible then
    v_out := v_out || jsonb_build_object('ineligibleReason', v_elig->>'ineligibleReason');
  end if;

  if v_state = 'included' and p_row.room_id is not null and p_row.resumed_at is not null then
    v_out := v_out || jsonb_build_object('resumedAtMs', atum_private.chat_memory_epoch_ms(p_row.resumed_at));
  end if;

  return v_out;
end $$;

-- §4.1 + §16 Binding Amendment #1:
-- Authoritative single-read gate for the drive-brain private PG connection.
-- Returns 0259 state/revision and chat-memory purge debt from ONE MVCC snapshot so read
-- admission and fresh release checks can never split revision and debt across two reads.
-- Purge writers remain allowed (`purgeAllowed = true`) while debt exists unless forgotten.
create function atum_private.chat_memory_gate(p_owner uuid) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_result jsonb;
begin
  if p_owner is null then
    raise exception 'brain_control_invalid';
  end if;

  select case
    when b.owner is null then null
    else jsonb_build_object(
      'owner', b.owner,
      'state', b.state,
      'revision', b.revision,
      'withdrawalId', b.withdrawal_id,
      'forgottenAt', b.forgotten_at,
      'chatMemoryRevision', coalesce(o.revision, 0),
      'purgeDebt', coalesce(d.purge_debt, false),
      'purgeOwedCount', coalesce(d.purge_owed_count, 0),
      'purgeAllowed', (b.state <> 'forgotten')
    )
  end
  into v_result
  from atum_private.brain_memory_control b
  left join atum_private.chat_memory_owner o
    on o.owner = b.owner
  left join lateral (
    select
      count(*) > 0 as purge_debt,
      count(*)::bigint as purge_owed_count
    from atum_private.chat_memory_room r
    where r.owner = b.owner
      and r.purge_due is not null
      and r.purge_due > coalesce(r.purged, 0)
  ) d on true
  where b.owner = p_owner;

  return v_result;
end $$;

-- ── 3. S10 Account Erasure Integration (§10) ─────────────────────────────────

-- Deletes the owner's rows across all four chat-memory tables while leaving
-- 0259 brain_memory_control (terminal forget) and all other owners untouched.
create function atum_private.chat_memory_erase_principal(p_principal uuid) returns void
language plpgsql set search_path = pg_catalog, pg_temp as $$
begin
  if p_principal is null then
    return;
  end if;

  -- Serialize with any concurrent chat-memory writer for this owner.
  perform pg_advisory_xact_lock(hashtextextended('atum.chat-memory:' || p_principal::text, 642));

  delete from atum_private.chat_memory_effect where owner = p_principal;
  delete from atum_private.chat_memory_capability where owner = p_principal or agent = p_principal;
  delete from atum_private.chat_memory_room where owner = p_principal;
  delete from atum_private.chat_memory_owner where owner = p_principal;
end $$;

-- Inject into deployed account_deletion_erase_principal right AFTER 0641's
-- work_phone_erase_principal(p), preserving 0617/0635/0636/0641 contiguous markers intact.
do $$
declare
  body text;
  marker text := 'perform atum_private.work_phone_erase_principal(p);';
  injection text := 'perform atum_private.chat_memory_erase_principal(p);';
begin
  body := pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure);
  if position(injection in body) > 0 then
    raise exception '0642 account deletion erasure already registered';
  end if;
  if length(body) - length(replace(body, marker, '')) <> length(marker) then
    raise exception '0642 account deletion erasure predecessor drift';
  end if;
  execute replace(body, marker, marker || E'\n ' || injection);
end $$;

revoke all on function
  atum_private.chat_memory_room_id_valid(text),
  atum_private.chat_memory_epoch_ms(timestamptz),
  atum_private.chat_memory_eligibility(uuid, text),
  atum_private.chat_memory_capability_enforced(uuid, text),
  atum_private.chat_memory_bump_0259(uuid),
  atum_private.chat_memory_room_json(uuid, text, atum_private.chat_memory_room),
  atum_private.chat_memory_erase_principal(uuid)
from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress, atum_ratelimit_preparer;

-- Private PG connection grant for drive-brain (exact same boundary as 0259 brain_memory_control).
revoke all on function atum_private.chat_memory_gate(uuid)
from public, anon, authenticated, ledger_service, atum_drive_ingress, atum_ratelimit_preparer;
grant execute on function atum_private.chat_memory_gate(uuid) to service_role;

-- ── 4. Service-only RPCs (atum.*) ────────────────────────────────────────────

-- §4.1 Complete authoritative owner read for Shell owner route, collector, and agent reader.
create function atum.chat_memory_list(p_owner uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_rev bigint;
  v_rooms jsonb;
  v_collector_rooms jsonb;
begin
  if p_owner is null then
    raise exception 'chat_memory_invalid' using errcode = '22023';
  end if;

  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then
    raise exception 'chat_memory_denied' using errcode = '42501';
  end if;

  select coalesce((select revision from atum_private.chat_memory_owner where owner = p_owner), 0)
  into v_rev;

  select
    coalesce(
      jsonb_agg(atum_private.chat_memory_room_json(p_owner, r.room_id, r) order by r.room_id asc),
      '[]'::jsonb
    ),
    coalesce(
      jsonb_agg(
        jsonb_build_object(
          'roomId', r.room_id,
          'state', r.state,
          'generation', r.generation,
          'resumeToken', r.resume_token,
          'resumePosition', r.resume_position,
          'resumedAtMs', atum_private.chat_memory_epoch_ms(r.resumed_at),
          'purgeDue', r.purge_due,
          'purged', r.purged,
          'sinkEpoch', r.sink_epoch,
          'purgeOwed', (r.purge_due is not null and r.purge_due > coalesce(r.purged, 0))
        )
        order by r.room_id asc
      ),
      '[]'::jsonb
    )
  into v_rooms, v_collector_rooms
  from atum_private.chat_memory_room r
  where r.owner = p_owner;

  return jsonb_build_object(
    'v', 1,
    'revision', v_rev,
    'rooms', v_rooms,
    'collectorRooms', v_collector_rooms
  );
end $$;

-- §9.1 Single-room authoritative read (supports rooms with no row; never creates a row).
create function atum.chat_memory_room_read(p_owner uuid, p_room_id text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_row atum_private.chat_memory_room;
begin
  if p_owner is null or not atum_private.chat_memory_room_id_valid(p_room_id) then
    raise exception 'chat_memory_invalid' using errcode = '22023';
  end if;

  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then
    raise exception 'chat_memory_denied' using errcode = '42501';
  end if;

  select * into v_row
  from atum_private.chat_memory_room
  where owner = p_owner and room_id = p_room_id;

  return atum_private.chat_memory_room_json(p_owner, p_room_id, v_row);
end $$;

-- §4.1, §4.2, §4.3, §5.1 (Phase 1), §9.1, §9.3, §9.4:
-- ON (`p_excluded = true`) or OFF Phase 1 (`p_excluded = false`, moving excluded -> resuming).
create function atum.chat_memory_set(
  p_owner uuid,
  p_room_id text,
  p_excluded boolean,
  p_expected_generation bigint,
  p_request_id uuid
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_row atum_private.chat_memory_room;
  v_elig jsonb;
  v_current_gen bigint;
  v_new_gen bigint;
  v_0259_rev bigint;
  v_purge_due bigint;
  v_room_json jsonb;
begin
  if p_owner is null
     or not atum_private.chat_memory_room_id_valid(p_room_id)
     or p_excluded is null
     or p_expected_generation is null
     or p_expected_generation < 0
     or p_expected_generation > 9007199254740991
     or p_request_id is null then
    raise exception 'chat_memory_invalid' using errcode = '22023';
  end if;

  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then
    raise exception 'chat_memory_denied' using errcode = '42501';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('atum.chat-memory:' || p_owner::text, 642));

  select * into v_row
  from atum_private.chat_memory_room
  where owner = p_owner and room_id = p_room_id
  for update;

  -- Idempotent replay on matching requestId (§9.1, T6.2).
  if v_row.room_id is not null and v_row.last_request_id = p_request_id then
    if v_row.last_request_excluded is distinct from p_excluded then
      raise exception 'chat_memory_invalid' using errcode = '22023', detail = 'request_id_conflict';
    end if;
    return jsonb_build_object(
      'outcome', 'ok',
      'replayed', true,
      'needsBoundary', (v_row.state = 'resuming'),
      'room', v_row.last_request_result
    );
  end if;

  -- Eligibility check (§9.3): required for ON and for absent-row OFF; an existing excluded
  -- row may still turn OFF even if its placement was later revoked.
  if p_excluded or v_row.room_id is null then
    v_elig := atum_private.chat_memory_eligibility(p_owner, p_room_id);
    if not (v_elig->>'eligible')::boolean then
      return jsonb_build_object(
        'outcome', 'ineligible',
        'reason', v_elig->>'ineligibleReason',
        'room', atum_private.chat_memory_room_json(p_owner, p_room_id, v_row)
      );
    end if;
  end if;

  -- Exact generation precondition (§9.1, T6.1).
  v_current_gen := coalesce(v_row.generation, 0);
  if p_expected_generation <> v_current_gen then
    return jsonb_build_object(
      'outcome', 'generation_conflict',
      'room', atum_private.chat_memory_room_json(p_owner, p_room_id, v_row)
    );
  end if;

  if p_excluded then
    -- Per-room capability required to turn ON (§9.4, T6.6).
    if not atum_private.chat_memory_capability_enforced(p_owner, p_room_id) then
      return jsonb_build_object(
        'outcome', 'enforcement_unavailable',
        'room', atum_private.chat_memory_room_json(p_owner, p_room_id, v_row)
      );
    end if;

    -- Already excluded: idempotent record of requestId without spurious generation churn.
    if v_row.room_id is not null and v_row.state = 'excluded' then
      v_room_json := atum_private.chat_memory_room_json(p_owner, p_room_id, v_row);
      update atum_private.chat_memory_room
         set last_request_id = p_request_id,
             last_request_excluded = true,
             last_request_result = v_room_json,
             updated_at = clock_timestamp()
       where owner = p_owner and room_id = p_room_id;
      return jsonb_build_object('outcome', 'ok', 'replayed', false, 'needsBoundary', false, 'room', v_room_json);
    end if;

    -- Transition absent / included / resuming -> excluded.
    insert into atum_private.chat_memory_owner (owner, revision, updated_at)
    values (p_owner, 1, clock_timestamp())
    on conflict (owner) do update
      set revision = atum_private.chat_memory_owner.revision + 1,
          updated_at = clock_timestamp()
    returning revision into v_new_gen;

    -- §4.2 Rule 2: bump 0259 revision & notify in the same transaction.
    v_0259_rev := atum_private.chat_memory_bump_0259(p_owner);

    -- §4.3: create purge obligation ONLY when a non-forgotten 0259 row exists.
    if v_0259_rev is not null then
      v_purge_due := v_new_gen;
    else
      v_purge_due := v_row.purge_due;
    end if;

    insert into atum_private.chat_memory_room (
      owner, room_id, state, generation,
      resume_token, resume_position, resumed_at,
      purge_due, purged, sink_epoch,
      updated_at
    ) values (
      p_owner, p_room_id, 'excluded', v_new_gen,
      null, null, null,
      v_purge_due, v_row.purged, v_row.sink_epoch,
      clock_timestamp()
    )
    on conflict (owner, room_id) do update
      set state = 'excluded',
          generation = excluded.generation,
          resume_token = null,
          resume_position = null,
          resumed_at = null,
          purge_due = excluded.purge_due,
          updated_at = clock_timestamp()
    returning * into v_row;

    v_room_json := atum_private.chat_memory_room_json(p_owner, p_room_id, v_row);

    update atum_private.chat_memory_room
       set last_request_id = p_request_id,
           last_request_excluded = true,
           last_request_result = v_room_json
     where owner = p_owner and room_id = p_room_id;

    return jsonb_build_object(
      'outcome', 'ok',
      'replayed', false,
      'needsBoundary', false,
      'room', v_room_json
    );
  else
    -- OFF Phase 1 (§5.1):
    -- Absent row or already included -> no-op (never manufacture a boundary on an untouched room).
    if v_row.room_id is null or v_row.state = 'included' then
      v_room_json := atum_private.chat_memory_room_json(p_owner, p_room_id, v_row);
      if v_row.room_id is not null then
        update atum_private.chat_memory_room
           set last_request_id = p_request_id,
               last_request_excluded = false,
               last_request_result = v_room_json,
               updated_at = clock_timestamp()
         where owner = p_owner and room_id = p_room_id;
      end if;
      return jsonb_build_object('outcome', 'ok', 'replayed', false, 'needsBoundary', false, 'room', v_room_json);
    end if;

    -- Already resuming -> caller proceeds to probe & Phase 2.
    if v_row.state = 'resuming' then
      v_room_json := atum_private.chat_memory_room_json(p_owner, p_room_id, v_row);
      update atum_private.chat_memory_room
         set last_request_id = p_request_id,
             last_request_excluded = false,
             last_request_result = v_room_json,
             updated_at = clock_timestamp()
       where owner = p_owner and room_id = p_room_id;
      return jsonb_build_object('outcome', 'ok', 'replayed', false, 'needsBoundary', true, 'room', v_room_json);
    end if;

    -- excluded -> resuming: bump owner revision & 0259 fence; preserve purge_due/purged/sink_epoch.
    insert into atum_private.chat_memory_owner (owner, revision, updated_at)
    values (p_owner, 1, clock_timestamp())
    on conflict (owner) do update
      set revision = atum_private.chat_memory_owner.revision + 1,
          updated_at = clock_timestamp()
    returning revision into v_new_gen;

    perform atum_private.chat_memory_bump_0259(p_owner);

    update atum_private.chat_memory_room
       set state = 'resuming',
           generation = v_new_gen,
           resume_token = null,
           resume_position = null,
           resumed_at = null,
           updated_at = clock_timestamp()
     where owner = p_owner and room_id = p_room_id
    returning * into v_row;

    v_room_json := atum_private.chat_memory_room_json(p_owner, p_room_id, v_row);

    update atum_private.chat_memory_room
       set last_request_id = p_request_id,
           last_request_excluded = false,
           last_request_result = v_room_json
     where owner = p_owner and room_id = p_room_id;

    return jsonb_build_object(
      'outcome', 'ok',
      'replayed', false,
      'needsBoundary', true,
      'room', v_room_json
    );
  end if;
end $$;

-- §5.1 Phase 2: store probed Matrix boundary token & stream position, move resuming -> included,
-- bump owner revision & 0259 revision/notify. Preserves purge_due, purged, and sink_epoch.
create function atum.chat_memory_set_boundary(
  p_owner uuid,
  p_room_id text,
  p_generation bigint,
  p_token text,
  p_position bigint
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_row atum_private.chat_memory_room;
  v_new_gen bigint;
  v_room_json jsonb;
begin
  if p_owner is null
     or not atum_private.chat_memory_room_id_valid(p_room_id)
     or p_generation is null
     or p_generation < 1
     or p_generation > 9007199254740991
     or p_token is null
     or length(p_token) < 1
     or length(p_token) > 2048
     or p_position is null
     or p_position < 0
     or p_position > 9007199254740991 then
    raise exception 'chat_memory_invalid' using errcode = '22023';
  end if;

  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then
    raise exception 'chat_memory_denied' using errcode = '42501';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('atum.chat-memory:' || p_owner::text, 642));

  select * into v_row
  from atum_private.chat_memory_room
  where owner = p_owner and room_id = p_room_id
  for update;

  if v_row.room_id is null or v_row.state <> 'resuming' or v_row.generation <> p_generation then
    return jsonb_build_object(
      'outcome', 'generation_conflict',
      'room', atum_private.chat_memory_room_json(p_owner, p_room_id, v_row)
    );
  end if;

  insert into atum_private.chat_memory_owner (owner, revision, updated_at)
  values (p_owner, 1, clock_timestamp())
  on conflict (owner) do update
    set revision = atum_private.chat_memory_owner.revision + 1,
        updated_at = clock_timestamp()
  returning revision into v_new_gen;

  -- §4.2 Rule 2: bump 0259 revision & notify in the same transaction.
  perform atum_private.chat_memory_bump_0259(p_owner);

  update atum_private.chat_memory_room
     set state = 'included',
         generation = v_new_gen,
         resume_token = p_token,
         resume_position = p_position,
         resumed_at = clock_timestamp(),
         updated_at = clock_timestamp()
   where owner = p_owner and room_id = p_room_id
  returning * into v_row;

  v_room_json := atum_private.chat_memory_room_json(p_owner, p_room_id, v_row);

  -- Keep T6.2 OFF idempotent replay aligned with the finalized included outcome.
  if v_row.last_request_id is not null and v_row.last_request_excluded = false then
    update atum_private.chat_memory_room
       set last_request_result = v_room_json
     where owner = p_owner and room_id = p_room_id;
  end if;

  return jsonb_build_object(
    'outcome', 'ok',
    'room', v_room_json
  );
end $$;

-- §1 Rule 1 + §7.1: Admission check for a source event at stream position p_position.
create function atum.chat_memory_check(
  p_owner uuid,
  p_room_id text,
  p_position bigint
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_row atum_private.chat_memory_room;
  v_decision text;
begin
  if p_owner is null
     or not atum_private.chat_memory_room_id_valid(p_room_id)
     or (p_position is not null and (p_position < 0 or p_position > 9007199254740991)) then
    raise exception 'chat_memory_invalid' using errcode = '22023';
  end if;

  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then
    raise exception 'chat_memory_denied' using errcode = '42501';
  end if;

  select * into v_row
  from atum_private.chat_memory_room
  where owner = p_owner and room_id = p_room_id;

  if not found then
    return jsonb_build_object(
      'decision', 'eligible',
      'state', 'included',
      'generation', 0,
      'resumePosition', null
    );
  end if;

  if v_row.state = 'excluded' then
    v_decision := 'excluded';
  elsif v_row.state = 'resuming' then
    v_decision := 'resuming';
  elsif p_position is null then
    -- Fail closed when a boundary exists and event position is unknown.
    v_decision := 'unknown';
  elsif p_position > v_row.resume_position then
    v_decision := 'eligible';
  else
    v_decision := 'stale';
  end if;

  return jsonb_build_object(
    'decision', v_decision,
    'state', v_row.state,
    'generation', v_row.generation,
    'resumePosition', v_row.resume_position
  );
end $$;

-- §7.3 + §16 Binding Amendment #4: Open a registered write effect (serialized against ON).
create function atum.chat_memory_effect_open(
  p_owner uuid,
  p_room_id text,
  p_position bigint,
  p_kind text
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_row atum_private.chat_memory_room;
  v_eff atum_private.chat_memory_effect;
  v_decision text;
  v_commit_by timestamptz;
begin
  if p_owner is null
     or not atum_private.chat_memory_room_id_valid(p_room_id)
     or p_kind is null
     or p_kind not in ('memory', 'skill', 'inbox', 'note')
     or (p_position is not null and (p_position < 0 or p_position > 9007199254740991)) then
    raise exception 'chat_memory_invalid' using errcode = '22023';
  end if;

  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then
    raise exception 'chat_memory_denied' using errcode = '42501';
  end if;

  -- Serialize with chat_memory_set so no effect can open concurrently with or after ON.
  perform pg_advisory_xact_lock(hashtextextended('atum.chat-memory:' || p_owner::text, 642));

  select * into v_row
  from atum_private.chat_memory_room
  where owner = p_owner and room_id = p_room_id;

  if found then
    if v_row.state = 'excluded' then
      v_decision := 'excluded';
    elsif v_row.state = 'resuming' then
      v_decision := 'resuming';
    elsif p_position is null then
      v_decision := 'unknown';
    elsif p_position <= v_row.resume_position then
      v_decision := 'stale';
    else
      v_decision := 'eligible';
    end if;

    if v_decision <> 'eligible' then
      return jsonb_build_object(
        'allowed', false,
        'decision', v_decision,
        'state', v_row.state,
        'generation', v_row.generation,
        'resumePosition', v_row.resume_position
      );
    end if;
  end if;

  v_commit_by := clock_timestamp() + interval '10 seconds';

  insert into atum_private.chat_memory_effect (owner, room_id, kind, state, commit_by)
  values (p_owner, p_room_id, p_kind, 'open', v_commit_by)
  returning * into v_eff;

  return jsonb_build_object(
    'allowed', true,
    'effectId', v_eff.effect_id,
    'roomId', v_eff.room_id,
    'kind', v_eff.kind,
    'state', v_eff.state,
    'generation', coalesce(v_row.generation, 0),
    'openedAtMs', atum_private.chat_memory_epoch_ms(v_eff.opened_at),
    'commitByMs', atum_private.chat_memory_epoch_ms(v_eff.commit_by)
  );
end $$;

-- §16 Binding Amendment #4: Serialized one-time gate claim against cancellation on the
-- effect row. A cancelled, closed, already-claimed, or expired effect can NEVER dispatch.
-- Expiry refuses new publication ONLY and never auto-closes the row.
create function atum.chat_memory_effect_claim(
  p_owner uuid,
  p_effect_id uuid,
  p_claimer text
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_eff atum_private.chat_memory_effect;
begin
  if p_owner is null
     or p_effect_id is null
     or p_claimer is null
     or length(p_claimer) < 1
     or length(p_claimer) > 256 then
    raise exception 'chat_memory_invalid' using errcode = '22023';
  end if;

  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then
    raise exception 'chat_memory_denied' using errcode = '42501';
  end if;

  select * into v_eff
  from atum_private.chat_memory_effect
  where effect_id = p_effect_id and owner = p_owner
  for update;

  if not found then
    return jsonb_build_object('claimed', false, 'reason', 'not_found');
  end if;

  if v_eff.kind <> 'note' then
    return jsonb_build_object(
      'claimed', false,
      'reason', 'not_claimable_kind',
      'kind', v_eff.kind,
      'state', v_eff.state
    );
  end if;

  if v_eff.state = 'closed' then
    return jsonb_build_object(
      'claimed', false,
      'reason', 'already_closed',
      'state', v_eff.state,
      'outcome', v_eff.outcome
    );
  end if;

  if v_eff.state = 'claimed' then
    return jsonb_build_object(
      'claimed', false,
      'reason', 'already_claimed',
      'state', v_eff.state,
      'claimedBy', v_eff.claimed_by
    );
  end if;

  if clock_timestamp() > v_eff.commit_by then
    return jsonb_build_object(
      'claimed', false,
      'reason', 'expired',
      'state', v_eff.state,
      'commitByMs', atum_private.chat_memory_epoch_ms(v_eff.commit_by)
    );
  end if;

  update atum_private.chat_memory_effect
     set state = 'claimed',
         claimed_at = clock_timestamp(),
         claimed_by = p_claimer
   where effect_id = p_effect_id
  returning * into v_eff;

  return jsonb_build_object(
    'claimed', true,
    'effectId', v_eff.effect_id,
    'roomId', v_eff.room_id,
    'kind', v_eff.kind,
    'state', v_eff.state,
    'claimedBy', v_eff.claimed_by,
    'claimedAtMs', atum_private.chat_memory_epoch_ms(v_eff.claimed_at),
    'commitByMs', atum_private.chat_memory_epoch_ms(v_eff.commit_by)
  );
end $$;

-- §16 Binding Amendment #4: Serialized pre-claim cancellation against gate claim on the
-- effect row. Strictly reserved for unclaimed GBrain `note` effects (`kind = 'note'`,
-- `state = 'open'`); local memory/skill/inbox effects cannot be cancelled and must close
-- only on terminal result or verified termination via `chat_memory_effect_close`.
create function atum.chat_memory_effect_cancel(
  p_owner uuid,
  p_effect_id uuid
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_eff atum_private.chat_memory_effect;
begin
  if p_owner is null or p_effect_id is null then
    raise exception 'chat_memory_invalid' using errcode = '22023';
  end if;

  select * into v_eff
  from atum_private.chat_memory_effect
  where effect_id = p_effect_id and owner = p_owner
  for update;

  if not found then
    return jsonb_build_object('cancelled', false, 'reason', 'not_found');
  end if;

  if v_eff.kind <> 'note' then
    return jsonb_build_object(
      'cancelled', false,
      'reason', 'not_cancellable_kind',
      'kind', v_eff.kind,
      'state', v_eff.state
    );
  end if;

  if v_eff.state = 'claimed' then
    return jsonb_build_object(
      'cancelled', false,
      'reason', 'already_claimed',
      'state', v_eff.state,
      'claimedBy', v_eff.claimed_by
    );
  end if;

  if v_eff.state = 'closed' then
    return jsonb_build_object(
      'cancelled', (v_eff.outcome = 'cancelled'),
      'alreadyClosed', true,
      'effectId', v_eff.effect_id,
      'state', v_eff.state,
      'outcome', v_eff.outcome
    );
  end if;

  update atum_private.chat_memory_effect
     set state = 'closed',
         closed_at = clock_timestamp(),
         outcome = 'cancelled'
   where effect_id = p_effect_id
  returning * into v_eff;

  return jsonb_build_object(
    'cancelled', true,
    'alreadyClosed', false,
    'effectId', v_eff.effect_id,
    'roomId', v_eff.room_id,
    'state', v_eff.state,
    'outcome', v_eff.outcome,
    'closedAtMs', atum_private.chat_memory_epoch_ms(v_eff.closed_at)
  );
end $$;

-- §7.3 + §16 Binding Amendment #4: Close an effect with a terminal result or verified termination.
-- Refuses 'cancelled' on an already-claimed effect; terminal outcome is immutable once closed.
create function atum.chat_memory_effect_close(
  p_effect_id uuid,
  p_outcome text
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_eff atum_private.chat_memory_effect;
begin
  if p_effect_id is null
     or p_outcome is null
     or p_outcome not in ('committed', 'failed', 'refused', 'aborted', 'cancelled', 'terminated') then
    raise exception 'chat_memory_invalid' using errcode = '22023';
  end if;

  select * into v_eff
  from atum_private.chat_memory_effect
  where effect_id = p_effect_id
  for update;

  if not found then
    return jsonb_build_object('closed', false, 'reason', 'not_found');
  end if;

  if v_eff.state = 'closed' then
    return jsonb_build_object(
      'closed', true,
      'alreadyClosed', true,
      'effectId', v_eff.effect_id,
      'roomId', v_eff.room_id,
      'state', v_eff.state,
      'outcome', v_eff.outcome
    );
  end if;

  if v_eff.kind <> 'note' and p_outcome = 'cancelled' then
    return jsonb_build_object(
      'closed', false,
      'reason', 'cannot_cancel_non_note',
      'kind', v_eff.kind,
      'state', v_eff.state
    );
  end if;

  if v_eff.state = 'claimed' and p_outcome = 'cancelled' then
    return jsonb_build_object(
      'closed', false,
      'reason', 'cannot_cancel_claimed',
      'state', v_eff.state,
      'claimedBy', v_eff.claimed_by
    );
  end if;

  update atum_private.chat_memory_effect
     set state = 'closed',
         closed_at = clock_timestamp(),
         outcome = p_outcome
   where effect_id = p_effect_id
  returning * into v_eff;

  return jsonb_build_object(
    'closed', true,
    'alreadyClosed', false,
    'effectId', v_eff.effect_id,
    'roomId', v_eff.room_id,
    'state', v_eff.state,
    'outcome', v_eff.outcome,
    'closedAtMs', atum_private.chat_memory_epoch_ms(v_eff.closed_at)
  );
end $$;

-- Host recovery reconciliation read: lists open/claimed effects for an owner (and optional room).
create function atum.chat_memory_effect_list_open(
  p_owner uuid,
  p_room_id text default null
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_effects jsonb;
begin
  if p_owner is null
     or (p_room_id is not null and not atum_private.chat_memory_room_id_valid(p_room_id)) then
    raise exception 'chat_memory_invalid' using errcode = '22023';
  end if;

  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then
    raise exception 'chat_memory_denied' using errcode = '42501';
  end if;

  select coalesce(
    jsonb_agg(
      jsonb_build_object(
        'effectId', e.effect_id,
        'roomId', e.room_id,
        'kind', e.kind,
        'state', e.state,
        'claimedBy', e.claimed_by,
        'openedAtMs', atum_private.chat_memory_epoch_ms(e.opened_at),
        'claimedAtMs', atum_private.chat_memory_epoch_ms(e.claimed_at),
        'commitByMs', atum_private.chat_memory_epoch_ms(e.commit_by)
      )
      order by e.opened_at asc, e.effect_id asc
    ),
    '[]'::jsonb
  )
  into v_effects
  from atum_private.chat_memory_effect e
  where e.owner = p_owner
    and e.closed_at is null
    and (p_room_id is null or e.room_id = p_room_id);

  return jsonb_build_object('effects', v_effects);
end $$;

-- §4.1 + §4.3: Records a sink-verified purge and preserves the sink's room epoch. Bumps nothing.
create function atum.chat_memory_purge_ack(
  p_owner uuid,
  p_room_id text,
  p_generation bigint,
  p_sink_epoch bigint
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_row atum_private.chat_memory_room;
begin
  if p_owner is null
     or not atum_private.chat_memory_room_id_valid(p_room_id)
     or p_generation is null
     or p_generation < 1
     or p_generation > 9007199254740991
     or p_sink_epoch is null
     or p_sink_epoch < 0
     or p_sink_epoch > 9007199254740991 then
    raise exception 'chat_memory_invalid' using errcode = '22023';
  end if;

  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then
    raise exception 'chat_memory_denied' using errcode = '42501';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('atum.chat-memory:' || p_owner::text, 642));

  select * into v_row
  from atum_private.chat_memory_room
  where owner = p_owner and room_id = p_room_id
  for update;

  if not found or v_row.purge_due is null or p_generation > v_row.purge_due then
    raise exception 'chat_memory_invalid' using errcode = '22023';
  end if;

  -- Bumps nothing: owner revision, room generation, and 0259 revision are untouched.
  update atum_private.chat_memory_room
     set purged = greatest(coalesce(purged, 0), p_generation),
         sink_epoch = greatest(coalesce(sink_epoch, 0), p_sink_epoch),
         updated_at = clock_timestamp()
   where owner = p_owner and room_id = p_room_id
  returning * into v_row;

  return jsonb_build_object(
    'outcome', 'ok',
    'roomId', v_row.room_id,
    'purgeDue', v_row.purge_due,
    'purged', v_row.purged,
    'sinkEpoch', v_row.sink_epoch,
    'knowledgeBase', case
      when v_row.purge_due > coalesce(v_row.purged, 0) then 'reconciling'
      else 'purged'
    end
  );
end $$;

-- §4.1 + §9.4: Records a per-room runtime enforcement capability observation verified
-- against the live placement and Hermes runtime binding.
create function atum.chat_memory_capability_observe(
  p_owner uuid,
  p_agent uuid,
  p_room_id text,
  p_binding_generation bigint,
  p_computer uuid,
  p_incarnation text
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_placement atum_private.agent_runtime_placements;
  v_runtime atum_private.agent_runtime;
  v_room_id text;
begin
  if p_owner is null
     or p_agent is null
     or (p_room_id is not null and not atum_private.chat_memory_room_id_valid(p_room_id))
     or p_binding_generation is null
     or p_binding_generation < 1
     or p_binding_generation > 9007199254740991
     or p_computer is null
     or p_incarnation is null
     or length(p_incarnation) < 1
     or length(p_incarnation) > 128 then
    raise exception 'chat_memory_invalid' using errcode = '22023';
  end if;

  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then
    raise exception 'chat_memory_denied' using errcode = '42501';
  end if;

  if not exists (select 1 from atum.principals where id = p_agent and kind = 'agent' and state = 'active')
     or not exists (select 1 from atum.assistants where principal = p_agent and owner_principal = p_owner and status = 'active')
     or not exists (select 1 from atum.matrix_agents where owner = p_owner and principal = p_agent and app_id is null) then
    raise exception 'chat_memory_denied' using errcode = '42501';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('atum.chat-memory:' || p_owner::text, 642));

  select * into v_placement
  from atum_private.agent_runtime_placements
  where owner = p_owner and agent = p_agent and state <> 'revoked'
  for share;

  if not found or v_placement.room_id is null or not atum_private.chat_memory_room_id_valid(v_placement.room_id) then
    raise exception 'chat_memory_denied' using errcode = '42501', detail = 'no_verified_binding';
  end if;

  v_room_id := v_placement.room_id;
  if p_room_id is not null and p_room_id <> v_room_id then
    raise exception 'chat_memory_denied' using errcode = '42501', detail = 'room_mismatch';
  end if;

  if exists (select 1 from atum_private.company_private_cos_bindings where room = v_room_id) then
    raise exception 'chat_memory_denied' using errcode = '42501', detail = 'company_cos_room';
  end if;

  select * into v_runtime
  from atum_private.agent_runtime
  where owner = p_owner and agent = p_agent
  for share;

  if not found
     or v_runtime.runtime <> 'hermes'
     or v_runtime.state <> 'active'
     or v_runtime.generation <> p_binding_generation
     or v_runtime.computer is distinct from p_computer
     or v_runtime.incarnation is null
     or v_runtime.incarnation::text <> p_incarnation
     or not exists (
       select 1 from atum_private.agent_runtime_hosts h
       where h.computer = v_runtime.computer and h.incarnation = v_runtime.incarnation
     ) then
    raise exception 'chat_memory_denied' using errcode = '42501', detail = 'binding_stale';
  end if;

  insert into atum_private.chat_memory_capability (
    owner, agent, room_id, binding_generation, computer, incarnation, observed_at
  ) values (
    p_owner, p_agent, v_room_id, p_binding_generation, p_computer, p_incarnation, clock_timestamp()
  )
  on conflict (owner, agent) do update
    set room_id = excluded.room_id,
        binding_generation = excluded.binding_generation,
        computer = excluded.computer,
        incarnation = excluded.incarnation,
        observed_at = clock_timestamp();

  return jsonb_build_object(
    'outcome', 'ok',
    'owner', p_owner,
    'agent', p_agent,
    'roomId', v_room_id,
    'bindingGeneration', p_binding_generation,
    'computer', p_computer,
    'incarnation', p_incarnation,
    'enforced', true
  );
end $$;

-- ── 5. Least-privilege grants on service-only RPCs ───────────────────────────

do $$
declare
  f regprocedure;
begin
  for f in
    select p.oid::regprocedure
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'atum'
      and p.proname in (
        'chat_memory_list',
        'chat_memory_room_read',
        'chat_memory_set',
        'chat_memory_set_boundary',
        'chat_memory_check',
        'chat_memory_effect_open',
        'chat_memory_effect_claim',
        'chat_memory_effect_cancel',
        'chat_memory_effect_close',
        'chat_memory_effect_list_open',
        'chat_memory_purge_ack',
        'chat_memory_capability_observe'
      )
  loop
    execute format(
      'revoke all on function %s from public, anon, authenticated, ledger_service, atum_drive_ingress, atum_ratelimit_preparer',
      f
    );
    execute format('grant execute on function %s to service_role', f);
  end loop;
end $$;

notify pgrst, 'reload schema';
commit;
