-- Guarded rollback for 0639_paid_admission_hardening_and_stops.sql (Wave WP / Migration P).
--
-- Acquires ACCESS EXCLUSIVE lock on atum_private.audience_admission_stops first so no
-- concurrent audience_admission_stop_set can race with rollback.
-- Refuses if:
--   1. Active Migration R or Migration C behavior RPCs are installed (enforces §12 down order:
--      R before C before P, while allowing rollback after standard R/C downs that retain
--      provenance/carry columns and tables);
--   2. Any of the 5 replaced functions drifted from 0639's installed body;
--   3. Any admission stop row is currently set in atum_private.audience_admission_stops
--      (operator must explicitly clear all stops, including 'directory', via
--       atum.audience_admission_stop_set before rolling back).
-- Restores exact pre-0639 md5(prosrc) bodies and least-privilege grants for all 5 functions,
-- drops atum.audience_admission_stop_set and atum_private.audience_admission_stops,
-- and verifies all 5 restored md5(prosrc) hashes before commit.
begin;
set local lock_timeout = '5s';

do $guard$
declare
  v_stops bigint;
  v_scopes text;
  v_fn record;
  v_actual text;
begin
  if to_regclass('atum_private.audience_admission_stops') is null then
    raise exception '0639 rollback refused: atum_private.audience_admission_stops is absent';
  end if;

  lock table atum_private.audience_admission_stops in access exclusive mode;

  -- Enforce §12 down order: R before C before P.
  -- Check ONLY active behavior RPCs dropped by standard R down and standard C down.
  -- Never block on retained provenance/carry schema (guest_contacts.source, reach_closed_month,
  -- agent_public_access reach/carry columns, personal_contacts.origin, personal_contact_removals),
  -- which standard R down and standard C down intentionally keep (§4.5, §12).
  if exists (
    select 1
      from pg_catalog.pg_proc p
      join pg_catalog.pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'atum'
       and p.proname in (
         'contact_reach_bind',
         'contact_reach_unbind',
         'agent_contact_block'
       )
  ) then
    raise exception '0639 rollback refused: migration R behavior must be rolled back before P';
  end if;

  if exists (
    select 1
      from pg_catalog.pg_proc p
      join pg_catalog.pg_namespace n on n.oid = p.pronamespace
     where (
       n.nspname = 'atum'
       and p.proname in (
         'contact_invitation_peek',
         'contact_invitation_accept_connect',
         'contact_keep'
       )
     ) or (
       n.nspname = 'atum_private'
       and p.proname = 'contacts_auto_add_pair'
     )
  ) then
    raise exception '0639 rollback refused: migration C behavior must be rolled back before P';
  end if;

  -- Verify all 5 functions match 0639's exact installed bodies.
  for v_fn in select * from (values
    ('atum.guest_usage_ceiling(uuid,uuid,uuid,text)', '23fe6312185ae2cd6a2d71df8637b8a1'),
    ('atum.stranger_usage_ceiling(uuid,uuid,text)', '6b874e2b4af79df95a9da55bb9679252'),
    ('atum.invite_guard_agent_policies()', '2c7b24dbfcdba9ef5d90be43be0fffcf'),
    ('atum.directory_public_agents()', '950786bbac5747c2ea02e39fffe1bf4d'),
    ('atum.invite_guard_stranger_rooms()', '33a49680dbbc89d70842ffae738693d0')
  ) as t(signature, expected_md5) loop
    select md5(prosrc) into v_actual
      from pg_catalog.pg_proc
     where oid = to_regprocedure(v_fn.signature);
    if v_actual is distinct from v_fn.expected_md5 then
      raise exception '0639 rollback refused: function drift on % (expected %, got %)',
        v_fn.signature, v_fn.expected_md5, coalesce(v_actual, '<missing>');
    end if;
  end loop;

  -- Refuse while any admission stop is set.
  select count(*), string_agg(scope, ', ' order by scope)
    into v_stops, v_scopes
    from atum_private.audience_admission_stops;
  if v_stops > 0 then
    raise exception '0639 rollback refused: active admission stop(s) present (%)', v_scopes;
  end if;
end $guard$;

-- Restore exact 0534 body for atum.guest_usage_ceiling.
create or replace function atum.guest_usage_ceiling(p_owner uuid,p_agent uuid,p_contact uuid,p_key text)
returns bigint language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.guest_contacts; baseline bigint; month_start date := date_trunc('month',clock_timestamp() at time zone 'UTC')::date;
begin
 select * into c from atum_private.guest_contacts where id=p_contact and owner=p_owner and agent=p_agent for share;
 if not found or not c.enabled then return null; end if;
 perform 1 from atum_private.hermes_usage_keys where key_hash=p_key and payer=p_owner and agent=p_agent
   and audience_type='guest' and audience_scope_id=p_contact and (state->>'final')::boolean is not true;
 if not found then return null; end if;
 perform 1 from atum_private.agent_runtime where owner=p_owner and agent=p_agent and runtime='hermes' and state='active' for share;
 if not found then return null; end if;
 -- Reuse the provider's cumulative meter, not a resettable provider key limit.
 -- First observation in a month establishes the preceding lifetime baseline;
 -- rollout must settle/read the key before opening its next-month allowance.
 select m.baseline into baseline from atum_private.guest_key_months m where m.key_hash=p_key and m.month=month_start;
 if baseline is null then return null; end if;
 return baseline+c.monthly_micro_usd;
end $$;

-- Restore exact 0610 body for atum.stranger_usage_ceiling.
create or replace function atum.stranger_usage_ceiling(p_owner uuid, p_agent uuid, p_key text)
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

-- Restore exact 0610 bodies for the three Synapse exports.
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

drop function atum.audience_admission_stop_set(text, boolean, text);
drop table atum_private.audience_admission_stops;

-- Verify exact pre-0639 md5(prosrc) restoration for all five guarded functions.
do $verify$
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
      raise exception '0639 rollback verification failed on % (expected %, got %)',
        v_pred.signature, v_pred.expected_md5, coalesce(v_actual, '<missing>');
    end if;
  end loop;
end $verify$;

notify pgrst, 'reload schema';
commit;
