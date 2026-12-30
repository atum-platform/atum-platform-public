-- Wave WP (Migration P): Shared paid-admission hardening & emergency admission stops.
-- Plan: plan-contacts-discovery-and-reachability-v1-20261213.md (§7, §7.1, §7.2, §12; Astra R3 SHIP).
--
-- 1. Live payer-stop and block recheck at the shared billing/admission ceiling functions:
--    - atum.guest_usage_ceiling (0534) returns NULL when the owner has a row in
--      atum_private.hermes_payer_stops OR a block exists in atum_private.agent_stranger_blocks
--      for the contact (matched by visitor_principal via human_matrix_users or visitor_mxid).
--    - atum.stranger_usage_ceiling (0610) returns NULL when the owner has a row in
--      atum_private.hermes_payer_stops OR the 'stranger' admission stop is set.
-- 2. Emergency admission stop table & operator RPC:
--    - atum_private.audience_admission_stops (scope in ('stranger','contacts','directory')),
--      RLS enabled, zero client/service table privileges; installs 'directory' already set
--      so no assistant is listed publicly during the W0 canary (cleared at GA S11).
--    - atum.audience_admission_stop_set(p_scope, p_stopped, p_reason), service_role-only,
--      bumps hermes_cap_outbox for affected live keys so billing disables/reconciles them
--      on the next tick. Owner-made friends (source = 'owner') are never touched by any stop.
-- 3. Synapse exports replaced (md5-guarded) to honor admission stops:
--    - atum.invite_guard_agent_policies()   -> empty '{}' while 'stranger' stop is set.
--    - atum.directory_public_agents()       -> empty '[]' while 'stranger' or 'directory' stop is set.
--    - atum.invite_guard_stranger_rooms()   -> empty '{}' while 'stranger' stop is set.
--
-- Keeps all existing table grants unchanged (Astra R3 note #1). Zero client/service table grants.
begin;
set local lock_timeout = '5s';

-- 1. Verify exact live predecessor md5(prosrc) bodies before replacing any function.
do $guard$
declare
  v_pred record;
  v_actual text;
begin
  for v_pred in select * from (values
    ('atum.guest_usage_ceiling(uuid,uuid,uuid,text)', '7825870fc792d06792fc08da3dbdba71'),
    ('atum.stranger_usage_ceiling(uuid,uuid,text)', 'b78e13d9da0e45ec1640728f1a96ead4'),
    ('atum.invite_guard_agent_policies()', 'd15eb29d927033f63ddf18d967c99fce'),
    ('atum.directory_public_agents()', 'ff09db05295b3432f9ab0b0989c32bbe'),
    ('atum.invite_guard_stranger_rooms()', '849f3489d993354ca9f64bf0dac330bf')
  ) as t(signature, expected_md5) loop
    select md5(prosrc) into v_actual
      from pg_catalog.pg_proc
     where oid = to_regprocedure(v_pred.signature);
    if v_actual is distinct from v_pred.expected_md5 then
      raise exception '0639 predecessor drift on % (expected %, got %)',
        v_pred.signature, v_pred.expected_md5, coalesce(v_actual, '<missing>');
    end if;
  end loop;
end $guard$;

-- 2. Server-owned admission stop table (RLS enabled, all privileges revoked).
create table atum_private.audience_admission_stops (
  scope text primary key check (scope in ('stranger', 'contacts', 'directory')),
  reason text check (reason is null or length(reason) <= 500),
  set_at timestamptz not null default clock_timestamp()
);

alter table atum_private.audience_admission_stops enable row level security;
revoke all on table atum_private.audience_admission_stops
  from public, anon, authenticated, service_role;

-- Install the 'directory' scope already set so the public directory export stays empty
-- through the W0 canary until cleared explicitly at general availability (S11).
insert into atum_private.audience_admission_stops (scope, reason, set_at)
values ('directory', 'canary_default_stop', clock_timestamp());

-- 3. Operator-run emergency stop setter (service_role only; zero client access).
create function atum.audience_admission_stop_set(
  p_scope text,
  p_stopped boolean,
  p_reason text default null
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_reason text;
  v_set_at timestamptz;
  v_outbox_bumped bigint := 0;
begin
  if p_scope is null
     or p_scope not in ('stranger', 'contacts', 'directory')
     or p_stopped is null
     or (p_reason is not null and length(p_reason) > 500) then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('atum.audience-admission-stop:' || p_scope, 0));

  v_reason := nullif(btrim(p_reason), '');
  if p_stopped then
    insert into atum_private.audience_admission_stops (scope, reason, set_at)
    values (p_scope, v_reason, clock_timestamp())
    on conflict (scope) do update
      set reason = excluded.reason,
          set_at = excluded.set_at
    returning set_at into v_set_at;
  else
    delete from atum_private.audience_admission_stops
     where scope = p_scope;
    v_set_at := null;
    v_reason := null;
  end if;

  -- Wake billing outbox for live keys in the affected scope so the provider key
  -- is disabled (on stop) or reconciled (on clear) on the next billing tick.
  -- Owner-made friends (source = 'owner') are never touched by any admission stop.
  if p_scope = 'stranger' then
    update atum_private.hermes_cap_outbox o
       set revision = o.revision + 1
      from atum_private.hermes_usage_keys k
     where k.key_hash = o.key_hash
       and o.audience_type = 'stranger_pool'
       and (k.state->>'final')::boolean is not true;
    get diagnostics v_outbox_bumped = row_count;
  elsif p_scope = 'contacts' then
    -- Migration R adds guest_contacts.source ('owner' | 'contacts'). Before R is installed,
    -- every guest_contacts row is an owner-made friend and remains untouched.
    if exists (
      select 1
        from pg_catalog.pg_attribute
       where attrelid = 'atum_private.guest_contacts'::regclass
         and attname = 'source'
         and not attisdropped
    ) then
      execute $q$
        update atum_private.hermes_cap_outbox o
           set revision = o.revision + 1
          from atum_private.hermes_usage_keys k
          join atum_private.guest_contacts c
            on c.id = k.audience_scope_id
         where k.key_hash = o.key_hash
           and o.audience_type = 'guest'
           and k.audience_type = 'guest'
           and c.source = 'contacts'
           and (k.state->>'final')::boolean is not true
      $q$;
      get diagnostics v_outbox_bumped = row_count;
    end if;
  end if;

  return jsonb_build_object(
    'scope', p_scope,
    'stopped', p_stopped,
    'reason', v_reason,
    'setAt', v_set_at,
    'outboxBumped', v_outbox_bumped
  );
end $$;

revoke all on function atum.audience_admission_stop_set(text, boolean, text)
  from public, anon, authenticated, service_role;
grant execute on function atum.audience_admission_stop_set(text, boolean, text)
  to service_role;

-- 4. Replace atum.guest_usage_ceiling (live payer stop + owner/agent block recheck).
create or replace function atum.guest_usage_ceiling(
  p_owner uuid,
  p_agent uuid,
  p_contact uuid,
  p_key text
) returns bigint
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  c atum_private.guest_contacts;
  baseline bigint;
  month_start date := date_trunc('month', clock_timestamp() at time zone 'UTC')::date;
begin
  if p_owner is null or p_agent is null or p_contact is null or p_key is null then
    return null;
  end if;
  if exists (
    select 1 from atum_private.hermes_payer_stops s
     where s.payer = p_owner
  ) then
    return null;
  end if;
  select * into c
    from atum_private.guest_contacts
   where id = p_contact and owner = p_owner and agent = p_agent
     for share;
  if not found or not c.enabled then
    return null;
  end if;
  if exists (
    select 1 from atum_private.agent_stranger_blocks b
     where b.owner = p_owner
       and (b.agent is null or b.agent = p_agent)
       and (
         b.visitor_mxid = c.mxid
         or b.visitor_principal in (
           select h.principal
             from atum_private.human_matrix_users h
            where h.matrix_user = c.mxid
         )
       )
  ) then
    return null;
  end if;
  perform 1 from atum_private.hermes_usage_keys
   where key_hash = p_key
     and payer = p_owner
     and agent = p_agent
     and audience_type = 'guest'
     and audience_scope_id = p_contact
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
  -- Reuse the provider's cumulative meter, not a resettable provider key limit.
  -- First observation in a month establishes the preceding lifetime baseline;
  -- rollout must settle/read the key before opening its next-month allowance.
  select m.baseline into baseline
    from atum_private.guest_key_months m
   where m.key_hash = p_key and m.month = month_start;
  if baseline is null then
    return null;
  end if;
  return baseline + c.monthly_micro_usd;
end $$;

-- 5. Replace atum.stranger_usage_ceiling (live payer stop + 'stranger' admission stop).
create or replace function atum.stranger_usage_ceiling(
  p_owner uuid,
  p_agent uuid,
  p_key text
) returns bigint
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_access atum_private.agent_public_access;
  v_baseline bigint;
  v_month date := date_trunc('month', clock_timestamp() at time zone 'UTC')::date;
begin
  if p_owner is null or p_agent is null or p_key is null then
    return null;
  end if;
  if exists (
    select 1 from atum_private.hermes_payer_stops s
     where s.payer = p_owner
  ) then
    return null;
  end if;
  if exists (
    select 1 from atum_private.audience_admission_stops s
     where s.scope = 'stranger'
  ) then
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

revoke all on function
  atum.guest_usage_ceiling(uuid, uuid, uuid, text),
  atum.stranger_usage_ceiling(uuid, uuid, text)
  from public, anon, authenticated;
grant execute on function
  atum.guest_usage_ceiling(uuid, uuid, uuid, text),
  atum.stranger_usage_ceiling(uuid, uuid, text)
  to service_role;

do $$ begin
  if exists (select 1 from pg_roles where rolname = 'atum_gateway_billing') then
    grant execute on function
      atum.guest_usage_ceiling(uuid, uuid, uuid, text),
      atum.stranger_usage_ceiling(uuid, uuid, text)
      to atum_gateway_billing;
  end if;
end $$;

-- 6. Replace Synapse exports to honor 'stranger' and 'directory' admission stops.
create or replace function atum.invite_guard_agent_policies() returns jsonb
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
    and not exists (
      select 1 from atum_private.audience_admission_stops st
       where st.scope = 'stranger'
    )
$$;

create or replace function atum.directory_public_agents() returns jsonb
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
    and not exists (
      select 1 from atum_private.audience_admission_stops st
       where st.scope in ('stranger', 'directory')
    )
$$;

create or replace function atum.invite_guard_stranger_rooms() returns jsonb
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
    and not exists (
      select 1 from atum_private.audience_admission_stops st
       where st.scope = 'stranger'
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

notify pgrst, 'reload schema';
commit;
