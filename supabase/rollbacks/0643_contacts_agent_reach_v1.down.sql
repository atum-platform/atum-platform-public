-- Standard (behavior-only) rollback for 0643_contacts_agent_reach_v1.sql (Wave W2 / Migration R).
-- Plan: plan-contacts-discovery-and-reachability-v1-20261213.md (§6.3 rule 10, §11 R-40 & R-42, §12).
--
-- Actions:
--   1. Verifies all 0643 behavior RPCs and exact installed md5(prosrc) bodies before mutating.
--   2. Closes all enabled reach rows (source = 'contacts' -> enabled = false, reach_closed_month = current UTC month,
--      keeping source = 'contacts' so none become owner grants, and bumping hermes_cap_outbox).
--   3. Drops the contact-removal reach trigger, contact_reach_bind, contact_reach_unbind,
--      agent_contact_block, and the 5-arg public_agent_start_context overload.
--   4. Restores exact predecessor bodies (verified byte-for-byte by md5(prosrc)) and least-privilege grants
--      for all 9 replaced functions (enabling clean R -> C -> P standard down order).
--   5. KEEPS the data layer intact: guest_contacts.(source, reach_closed_month),
--      guest_contacts_source_guard trigger/helper, agent_public_access reach policy columns, and carry.
--
-- For irreversible provenance & carry removal (refuses while ANY source = 'contacts' row exists
-- OR ANY policy row holds a carry for the current UTC month), run:
--   supabase/rollbacks/0643_contacts_agent_reach_v1.data-drop.sql
begin;
set local lock_timeout = '5s';

do $guard$
declare
  v_fn record;
  v_actual text;
begin
  if to_regprocedure('atum.contact_reach_bind(uuid,uuid,text)') is null
     or to_regprocedure('atum.contact_reach_unbind(uuid,uuid,text)') is null
     or to_regprocedure('atum.agent_contact_block(uuid,uuid,text,boolean)') is null
     or to_regprocedure('atum.public_agent_start_context(uuid,text,text,text,text)') is null
     or to_regprocedure('atum_private.contacts_close_reach_on_remove()') is null
     or to_regprocedure('atum_private.contacts_reach_s10_prelock(uuid)') is null then
    raise exception '0643 rollback refused: behavior functions are not all installed';
  end if;

  for v_fn in select * from (values
    ('atum.guest_usage_ceiling(uuid,uuid,uuid,text)', '077bea85e3651dc3f9b5d212370fac6d'),
    ('atum.guest_contact_bind_intro(uuid,uuid,text,text,bigint)', '326bcd29405c599eb1c7c3b1fcf02b01'),
    ('atum.agent_public_access_read(uuid,uuid)', '5ad2dc97d1835919da6390d1c0408c18'),
    ('atum.agent_public_access_write(uuid,uuid,bigint,jsonb)', 'eb67ea6817c1a207d39c59ab57d420f4'),
    ('atum.agent_contact_block(uuid,uuid,text,boolean)', 'c70cb4d7b355407e3055232f4c7d2296'),
    ('atum.public_agent_start_context(uuid,text,text,text,text)', 'a59e902726c0b5cec57d405c4f867daa'),
    ('atum.contact_reach_bind(uuid,uuid,text)', 'd5274edd3382cd8071717be6a4fd1a6f'),
    ('atum.contact_reach_unbind(uuid,uuid,text)', '6a868608d3af64c26c0f7815b2f95a9d'),
    ('atum_private.contacts_close_reach_on_remove()', 'a50b2a9d9aabf726b62f741286a58f94'),
    ('atum_private.contacts_reach_s10_prelock(uuid)', 'c6819ed459043dc0e0ac1ced09f95b46'),
    ('atum_private.account_deletion_erase_principal(uuid,uuid,text)', 'cf381c35e70f7c01e819768c35047dcd'),
    ('atum_private.agent_contacts_add_carry(uuid,uuid,date,bigint)', 'ff47bad0a9216083f8b9fe5c7f0b581b'),
    ('atum_private.guest_contacts_source_guard()', '1fed5ce03d3542cb7cfec501f4cbf08a'),
    ('atum.agent_stranger_approve(uuid,uuid,uuid,boolean,bigint)', '0aaf9577a839de2cb2e78cf94302cba9'),
    ('atum.agent_stranger_block(uuid,uuid,uuid,boolean)', '3625f1a75970b05fa6e4d521d0398ac2'),
    ('atum.public_agent_start_context(uuid,text,text,text)', 'a07eaf3cb9dd109671c9ca4d367e7994'),
    ('atum.public_agent_start_bind(uuid,uuid,text,text)', 'b819b13d786b2f98cfda3ed6e36f5706'),
    ('atum.invite_guard_agent_policies()', '01a4a12380fef05887ddb845bb0cc95e')
  ) as t(signature, expected_md5) loop
    select md5(prosrc) into v_actual
      from pg_catalog.pg_proc
     where oid = to_regprocedure(v_fn.signature);
    if v_actual is distinct from v_fn.expected_md5 then
      raise exception '0643 rollback refused: function drift on % (expected %, got %)',
        v_fn.signature, v_fn.expected_md5, coalesce(v_actual, '<missing>');
    end if;
  end loop;
end $guard$;

-- Close all enabled reach rows (keeping source = 'contacts' and stamping reach_closed_month)
-- and wake billing cap outbox so provider keys disable on next tick.
do $close_reach$
declare
  v_month date := date_trunc('month', clock_timestamp() at time zone 'UTC')::date;
  v_closed uuid[];
begin
  perform set_config('atum.guest_writer', 'reach', true);
  with closed as (
    update atum_private.guest_contacts
       set enabled = false,
           reach_closed_month = v_month,
           revision = revision + 1
     where source = 'contacts'
       and enabled = true
    returning id
  )
  select array_agg(id) into v_closed from closed;
  perform set_config('atum.guest_writer', '', true);

  if v_closed is not null and cardinality(v_closed) > 0 then
    update atum_private.hermes_cap_outbox
       set revision = revision + 1
     where audience_type = 'guest'
       and audience_scope_id = any(v_closed);
  end if;
end $close_reach$;

-- Unregister 0643 S10 prelock hook from account_deletion_erase_principal before dropping helper.
do $s10_unhook$
declare
  body text;
  injected text := E'\n perform atum_private.contacts_reach_s10_prelock(p);';
begin
  body := pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure);
  if length(body) - length(replace(body, injected, '')) <> length(injected) then
    raise exception '0643 rollback refused: S10 prelock hook drift in account_deletion_erase_principal';
  end if;
  execute replace(body, injected, '');
end $s10_unhook$;

drop trigger personal_contacts_close_reach_on_remove on atum_private.personal_contacts;
drop function atum_private.contacts_close_reach_on_remove();
drop function atum_private.contacts_reach_s10_prelock(uuid);
drop function atum.contact_reach_bind(uuid, uuid, text);
drop function atum.contact_reach_unbind(uuid, uuid, text);
drop function atum.agent_contact_block(uuid, uuid, text, boolean);
drop function atum.public_agent_start_context(uuid, text, text, text, text);

-- Restore exact 0639 body for atum.guest_usage_ceiling.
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

-- Restore exact 0601 body for atum.guest_contact_bind_intro.
create or replace function atum.guest_contact_bind_intro(
  p_owner uuid,
  p_agent uuid,
  p_mxid text,
  p_room text,
  p_monthly_micro_usd bigint
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  c atum_private.guest_contacts;
begin
  if p_owner is null or p_agent is null
     or p_mxid is null or p_mxid !~ '^@[^[:space:],]{1,255}:[^[:space:],]{1,255}$'
     or p_room is null or p_room !~ '^![^[:space:],]{1,255}:[^[:space:],]{1,255}$'
     or p_monthly_micro_usd is null or p_monthly_micro_usd not between 1 and 10000000 then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  perform 1 from atum_private.agent_runtime
   where owner = p_owner and agent = p_agent and runtime = 'hermes' and state = 'active'
     for share;
  if not found then
    raise exception 'matrix_denied';
  end if;

  insert into atum_private.guest_contacts(owner, agent, mxid, room, enabled, monthly_micro_usd)
  values (p_owner, p_agent, p_mxid, p_room, true, p_monthly_micro_usd)
  on conflict (agent, mxid) do nothing
  returning * into c;
  if found then
    return to_jsonb(c);
  end if;

  select * into c
    from atum_private.guest_contacts
   where agent = p_agent and mxid = p_mxid
     for update;
  if not found or c.owner <> p_owner then
    raise exception 'matrix_denied';
  end if;

  if c.enabled then
    if c.room = p_room and c.monthly_micro_usd = p_monthly_micro_usd then
      return to_jsonb(c);
    elsif c.room = p_room then
      update atum_private.guest_contacts
         set monthly_micro_usd = p_monthly_micro_usd,
             revision = revision + 1
       where id = c.id
      returning * into c;
      update atum_private.hermes_cap_outbox
         set revision = revision + 1
       where audience_type = 'guest' and audience_scope_id = c.id;
      return to_jsonb(c);
    else
      return to_jsonb(c);
    end if;
  end if;

  update atum_private.guest_contacts
     set room = p_room,
         enabled = true,
         monthly_micro_usd = p_monthly_micro_usd,
         intro_event = case when room = p_room then intro_event else null end,
         intro_sent_at = case when room = p_room then intro_sent_at else null end,
         revision = revision + 1
   where id = c.id
  returning * into c;
  update atum_private.hermes_cap_outbox
     set revision = revision + 1
   where audience_type = 'guest' and audience_scope_id = c.id;
  return to_jsonb(c);
end $$;

-- Restore exact 0610 body for atum.agent_public_access_read.
create or replace function atum.agent_public_access_read(p_owner uuid, p_agent uuid)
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

-- Restore exact 0610 body for atum.agent_public_access_write.
create or replace function atum.agent_public_access_write(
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

-- Restore exact 0610 body for atum.agent_stranger_approve.
create or replace function atum.agent_stranger_approve(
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

-- Restore exact 0610 body for atum.agent_stranger_block.
create or replace function atum.agent_stranger_block(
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

-- Restore exact 0610 body for atum.public_agent_start_context.
create or replace function atum.public_agent_start_context(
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

-- Restore exact 0610 body for atum.public_agent_start_bind.
create or replace function atum.public_agent_start_bind(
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

-- Restore exact 0639 body for atum.invite_guard_agent_policies.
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

-- Restore least-privilege grants matching predecessors.
revoke all on function
  atum.guest_usage_ceiling(uuid, uuid, uuid, text),
  atum.guest_contact_bind_intro(uuid, uuid, text, text, bigint),
  atum.agent_public_access_read(uuid, uuid),
  atum.agent_public_access_write(uuid, uuid, bigint, jsonb),
  atum.agent_stranger_approve(uuid, uuid, uuid, boolean, bigint),
  atum.agent_stranger_block(uuid, uuid, uuid, boolean),
  atum.public_agent_start_context(uuid, text, text, text),
  atum.public_agent_start_bind(uuid, uuid, text, text)
from public, anon, authenticated;

grant execute on function
  atum.guest_usage_ceiling(uuid, uuid, uuid, text),
  atum.guest_contact_bind_intro(uuid, uuid, text, text, bigint),
  atum.agent_public_access_read(uuid, uuid),
  atum.agent_public_access_write(uuid, uuid, bigint, jsonb),
  atum.agent_stranger_approve(uuid, uuid, uuid, boolean, bigint),
  atum.agent_stranger_block(uuid, uuid, uuid, boolean),
  atum.public_agent_start_context(uuid, text, text, text),
  atum.public_agent_start_bind(uuid, uuid, text, text)
to service_role;

do $$ begin
  if exists (select 1 from pg_roles where rolname = 'atum_gateway_billing') then
    grant execute on function
      atum.guest_usage_ceiling(uuid, uuid, uuid, text)
    to atum_gateway_billing;
  end if;
end $$;

revoke all on function atum.invite_guard_agent_policies()
  from public, anon, authenticated, service_role;
grant execute on function atum.invite_guard_agent_policies()
  to atum_ratelimit_preparer;

-- Verify exact predecessor md5(prosrc) restoration for all 9 guarded functions.
do $verify$
declare
  v_pred record;
  v_actual text;
begin
  for v_pred in select * from (values
    ('atum.guest_usage_ceiling(uuid,uuid,uuid,text)', '23fe6312185ae2cd6a2d71df8637b8a1'),
    ('atum.guest_contact_bind_intro(uuid,uuid,text,text,bigint)', '6477f613a73f7851bf7f4131cce1524e'),
    ('atum.agent_public_access_read(uuid,uuid)', '277c6e608458ddedf7515d72d1fea459'),
    ('atum.agent_public_access_write(uuid,uuid,bigint,jsonb)', 'e8059808e672d452b9ae024d0c117810'),
    ('atum.agent_stranger_approve(uuid,uuid,uuid,boolean,bigint)', '8443e38973b090eae9257cc8986ed0c4'),
    ('atum.agent_stranger_block(uuid,uuid,uuid,boolean)', '67d1b72e72227c3088923f9af7e4556d'),
    ('atum.public_agent_start_context(uuid,text,text,text)', 'be95c7daafce10876e8c2a3a65051e68'),
    ('atum.public_agent_start_bind(uuid,uuid,text,text)', '19ca938c9929f465bf1d3f06a43f26ed'),
    ('atum.invite_guard_agent_policies()', '2c7b24dbfcdba9ef5d90be43be0fffcf')
  ) as t(signature, expected_md5) loop
    select md5(prosrc) into v_actual
      from pg_catalog.pg_proc
     where oid = to_regprocedure(v_pred.signature);
    if v_actual is distinct from v_pred.expected_md5 then
      raise exception '0643 rollback verification failed on % (expected %, got %)',
        v_pred.signature, v_pred.expected_md5, coalesce(v_actual, '<missing>');
    end if;
  end loop;
end $verify$;

notify pgrst, 'reload schema';
commit;
