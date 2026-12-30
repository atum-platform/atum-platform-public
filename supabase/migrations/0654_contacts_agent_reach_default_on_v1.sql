-- REQ-BOT-COMMS-SETTINGS-AND-CONTACTS-DEFAULT-01 (Migration 0654):
-- Flip personal-agent Contacts reachability default from Off (only_me / contacts_reach=false)
-- to Contacts-only ON (friends / contacts_reach=true), keeping OD-6 caps ($0.50/contact,
-- $10/month total), per-contact blocklist, sticky owner disables, and one-tap Off toggle.
--
-- Standing invariants preserved:
--   - Existing rows (revision >= 1) in atum_private.agent_public_access are NEVER mutated
--     (owners who explicitly wrote only_me or contacts_reach = false remain 100% preserved).
--   - Default-ON admission strictly enforces:
--       * personal agents only (human active owner, agent active, assistants.status = 'active',
--         matrix_agents.app_id is null, agent_runtime runtime = 'hermes', state = 'active',
--         desired = 'running'; never company agents, never app bots, never Atum Review Team),
--       * atum_private.stranger_pool_funding_ready(owner, agent) (fail closed when unfunded),
--       * audience_admission_stops (scope = 'contacts') -> PT503 contacts_reach_paused,
--       * manual personal contact only (personal_contacts.origin = 'manual', OD-7 = No),
--       * sticky owner disable (guest_contacts source = 'owner' and enabled = false),
--       * per-contact & global blocklist (agent_stranger_blocks, zero block oracle).
--   - Rule 0 monotonic monthly allocation preserved even when no policy row existed yet
--     (agent_contacts_add_carry materializes default-ON row with carry for active owners only).
--   - Client-trust invariant: zero client-writable server-owned columns; exact 0643 ACLs.
--
-- Rollback:
--   supabase/rollbacks/0654_contacts_agent_reach_default_on_v1.down.sql
begin;
set local lock_timeout = '5s';

-- ── 1. Predecessor & re-apply guard ──────────────────────────────────────────

do $guard$
declare
  v_pred record;
  v_actual text;
begin
  if to_regclass('atum_private.agent_public_access') is null
     or to_regclass('atum_private.personal_contacts') is null
     or to_regclass('atum_private.audience_admission_stops') is null then
    raise exception '0654 predecessor missing: migration 0643 (contacts reach v1) is required';
  end if;

  -- Verify all 7 replaced 0643 functions match exact live md5(prosrc).
  -- Also acts as an exact re-apply guard once 0654 is installed.
  for v_pred in select * from (values
    ('atum_private.agent_contacts_add_carry(uuid,uuid,date,bigint)', 'ff47bad0a9216083f8b9fe5c7f0b581b'),
    ('atum.agent_public_access_read(uuid,uuid)', '5ad2dc97d1835919da6390d1c0408c18'),
    ('atum.agent_public_access_write(uuid,uuid,bigint,jsonb)', 'eb67ea6817c1a207d39c59ab57d420f4'),
    ('atum.public_agent_start_context(uuid,text,text,text,text)', 'a59e902726c0b5cec57d405c4f867daa'),
    ('atum.contact_reach_bind(uuid,uuid,text)', 'd5274edd3382cd8071717be6a4fd1a6f'),
    ('atum.public_agent_start_bind(uuid,uuid,text,text)', 'b819b13d786b2f98cfda3ed6e36f5706'),
    ('atum.invite_guard_agent_policies()', '01a4a12380fef05887ddb845bb0cc95e')
  ) as t(signature, expected_md5) loop
    select md5(prosrc) into v_actual
      from pg_catalog.pg_proc
     where oid = to_regprocedure(v_pred.signature);
    if v_actual is distinct from v_pred.expected_md5 then
      raise exception '0654 predecessor drift on % (expected %, got %)',
        v_pred.signature, v_pred.expected_md5, coalesce(v_actual, '<missing>');
    end if;
  end loop;
end $guard$;

-- ── 2. Column defaults (metadata-only; NEVER mutates existing rows) ──────────

alter table atum_private.agent_public_access
  alter column audience_mode set default 'friends',
  alter column contacts_reach set default true;

-- ── 3. Replaced functions ────────────────────────────────────────────────────

-- 3.1 Replace atum_private.agent_contacts_add_carry:
-- Preserves Rule 0 monotonic monthly carry even when a default-ON agent has no
-- agent_public_access row yet, without creating rows during owner S10 erasure.
create or replace function atum_private.agent_contacts_add_carry(
  p_owner uuid,
  p_agent uuid,
  p_month date,
  p_delta bigint
) returns void
language plpgsql set search_path = pg_catalog, pg_temp as $$
begin
  if p_owner is null or p_agent is null or p_month is null or p_delta is null or p_delta <= 0 then
    return;
  end if;

  update atum_private.agent_public_access
     set contacts_carry_micro_usd = case
           when contacts_carry_month = p_month then contacts_carry_micro_usd + p_delta
           else p_delta
         end,
         contacts_carry_month = p_month
   where agent = p_agent
     and owner = p_owner;

  if not found then
    if exists (
      select 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active'
    ) and exists (
      select 1 from atum.principals where id = p_agent and kind = 'agent' and state = 'active'
    ) then
      insert into atum_private.agent_public_access (
        agent, owner, audience_mode, contacts_reach,
        contact_monthly_micro_usd, contacts_monthly_budget_micro_usd,
        contacts_carry_month, contacts_carry_micro_usd
      ) values (
        p_agent, p_owner, 'friends', true,
        500000, 10000000,
        p_month, p_delta
      )
      on conflict (agent) do update
        set contacts_carry_micro_usd = case
              when agent_public_access.contacts_carry_month = excluded.contacts_carry_month
                then agent_public_access.contacts_carry_micro_usd + excluded.contacts_carry_micro_usd
              else excluded.contacts_carry_micro_usd
            end,
            contacts_carry_month = excluded.contacts_carry_month
        where agent_public_access.owner = p_owner;
    end if;
  end if;
end $$;

-- 3.2 Replace atum.agent_public_access_read:
-- When no explicit row exists (revision = 0), returns Contacts-only ON defaults:
-- audienceMode = 'friends', contactsReach = true, $0.50/contact, $10/month total.
create or replace function atum.agent_public_access_read(p_owner uuid, p_agent uuid)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_row atum_private.agent_public_access;
  v_month date := date_trunc('month', clock_timestamp() at time zone 'UTC')::date;
  v_row_alloc bigint := 0;
  v_carry bigint := 0;
  v_allocated bigint := 0;
  v_contacts_spend bigint := 0;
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

  select coalesce(sum(gc.monthly_micro_usd), 0)::bigint into v_row_alloc
    from atum_private.guest_contacts gc
   where gc.owner = p_owner
     and gc.agent = p_agent
     and gc.source = 'contacts'
     and (gc.enabled or gc.reach_closed_month = v_month);

  select coalesce(sum(greatest(0::bigint, coalesce((k.state->>'settled')::bigint, 0) - m.baseline)), 0)::bigint
    into v_contacts_spend
    from atum_private.guest_contacts gc
    join atum_private.hermes_usage_keys k
      on k.payer = p_owner
     and k.agent = p_agent
     and k.audience_type = 'guest'
     and k.audience_scope_id = gc.id
    join atum_private.guest_key_months m
      on m.key_hash = k.key_hash
     and m.month = v_month
   where gc.owner = p_owner
     and gc.agent = p_agent
     and gc.source = 'contacts';

  if v_row.agent is null then
    return jsonb_build_object(
      'audienceMode', 'friends',
      'publicDiscoverable', false,
      'publicBio', null,
      'publicGreeting', null,
      'strangerMonthlyMicroUsd', 0,
      'strangerDailyTurns', 5,
      'strangerMaxMonthlyVisitors', 50,
      'payerMode', 'owner_capped',
      'fundingReady', atum_private.stranger_pool_funding_ready(p_owner, p_agent),
      'contactsReach', true,
      'contactMonthlyMicroUsd', 500000,
      'contactsMonthlyBudgetMicroUsd', 10000000,
      'contactsAllocatedMicroUsd', v_row_alloc,
      'contactsSpendMicroUsd', v_contacts_spend,
      'revision', 0
    );
  end if;

  v_carry := case
    when v_row.contacts_carry_month = v_month then coalesce(v_row.contacts_carry_micro_usd, 0)
    else 0::bigint
  end;
  v_allocated := v_row_alloc + v_carry;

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
    'contactsReach', v_row.contacts_reach,
    'contactMonthlyMicroUsd', v_row.contact_monthly_micro_usd,
    'contactsMonthlyBudgetMicroUsd', v_row.contacts_monthly_budget_micro_usd,
    'contactsAllocatedMicroUsd', v_allocated,
    'contactsSpendMicroUsd', v_contacts_spend,
    'revision', v_row.revision
  );
end $$;

-- 3.3 Replace atum.agent_public_access_write:
-- Aligns implicit revision = 0 baseline with Contacts-only ON defaults so one-tap Off
-- (audienceMode = 'only_me' or contactsReach = false), cap edits, and toggling back ON
-- all transition cleanly while closing any default-ON reach rows when turned OFF.
create or replace function atum.agent_public_access_write(
  p_owner uuid,
  p_agent uuid,
  p_expected_revision bigint,
  p_input jsonb
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_existing atum_private.agent_public_access;
  v_row atum_private.agent_public_access;
  v_month date := date_trunc('month', clock_timestamp() at time zone 'UTC')::date;
  v_cur_rev bigint;
  v_mode text;
  v_discoverable boolean;
  v_bio text;
  v_greeting text;
  v_monthly bigint;
  v_daily integer;
  v_max_visitors integer;
  v_contacts_reach boolean;
  v_contact_cap bigint;
  v_contacts_budget bigint;
  v_prev_mode text;
  v_prev_reach boolean;
  v_prev_effective_reach boolean;
  v_prev_contact_cap bigint;
  v_prev_contacts_budget bigint;
  v_effective_reach boolean;
  v_expands_reach boolean;
  v_enables_strangers boolean;
  v_assistant_status text;
  v_rt_state text;
  v_rt_desired text;
  v_row_alloc bigint := 0;
  v_carry bigint := 0;
  v_allocated bigint := 0;
  v_contacts_spend bigint := 0;
  v_bumped_guests uuid[];
begin
  if p_owner is null or p_agent is null or p_expected_revision is null or p_expected_revision < 0
     or p_input is null or jsonb_typeof(p_input) <> 'object' then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  -- Strictly disallow client writes to server-owned columns (carry, allocated, revision, owner, etc.).
  if p_input - array[
    'audienceMode', 'publicDiscoverable', 'publicBio', 'publicGreeting',
    'strangerMonthlyMicroUsd', 'strangerDailyTurns', 'strangerMaxMonthlyVisitors',
    'contactsReach', 'contactMonthlyMicroUsd', 'contactsMonthlyBudgetMicroUsd'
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
  ) then
    raise exception 'matrix_denied';
  end if;

  -- Lifecycle fence (§6.5): lock assistant & runtime rows FOR SHARE BEFORE taking the policy lock.
  select s.status into v_assistant_status
    from atum.assistants s
   where s.owner_principal = p_owner
     and s.principal = p_agent
     for share;
  if not found then
    raise exception 'matrix_denied';
  end if;

  select rt.state, rt.desired into v_rt_state, v_rt_desired
    from atum_private.agent_runtime rt
   where rt.owner = p_owner
     and rt.agent = p_agent
     and rt.runtime = 'hermes'
     for share;
  if not found then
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

  v_prev_mode := coalesce(v_existing.audience_mode, 'friends');
  v_prev_reach := coalesce(v_existing.contacts_reach, true);
  v_prev_effective_reach := v_prev_reach and v_prev_mode <> 'only_me';
  v_prev_contact_cap := coalesce(v_existing.contact_monthly_micro_usd, 500000);
  v_prev_contacts_budget := coalesce(v_existing.contacts_monthly_budget_micro_usd, 10000000);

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

  -- Reach fields (§6.1, §6.7, 0654 default-ON).
  if p_input ? 'contactsReach' then
    if jsonb_typeof(p_input->'contactsReach') <> 'boolean' then
      raise exception 'matrix_invalid' using errcode = '22023';
    end if;
    v_contacts_reach := (p_input->>'contactsReach')::boolean;
    if v_mode = 'only_me' and v_contacts_reach then
      raise exception 'matrix_invalid' using errcode = '22023';
    end if;
  else
    if v_mode = 'only_me' then
      v_contacts_reach := false;
    elsif v_prev_mode = 'only_me' and v_mode <> 'only_me' then
      -- §6.7: Moving away from explicit only_me without contactsReach keeps reach false.
      v_contacts_reach := false;
    else
      v_contacts_reach := v_prev_reach;
    end if;
  end if;

  if p_input ? 'contactMonthlyMicroUsd' then
    if jsonb_typeof(p_input->'contactMonthlyMicroUsd') <> 'number'
       or (p_input->>'contactMonthlyMicroUsd') !~ '^[0-9]+$' then
      raise exception 'matrix_invalid' using errcode = '22023';
    end if;
    v_contact_cap := (p_input->>'contactMonthlyMicroUsd')::bigint;
  else
    v_contact_cap := coalesce(v_existing.contact_monthly_micro_usd, 500000);
  end if;
  if v_contact_cap not between 0 and 10000000 then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  if p_input ? 'contactsMonthlyBudgetMicroUsd' then
    if jsonb_typeof(p_input->'contactsMonthlyBudgetMicroUsd') <> 'number'
       or (p_input->>'contactsMonthlyBudgetMicroUsd') !~ '^[0-9]+$' then
      raise exception 'matrix_invalid' using errcode = '22023';
    end if;
    v_contacts_budget := (p_input->>'contactsMonthlyBudgetMicroUsd')::bigint;
  else
    v_contacts_budget := coalesce(v_existing.contacts_monthly_budget_micro_usd, 10000000);
  end if;
  if v_contacts_budget not between 0 and 50000000 then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  if v_contacts_reach and (v_contact_cap < 1 or v_contacts_budget < v_contact_cap) then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  v_effective_reach := v_contacts_reach and v_mode <> 'only_me';

  -- Narrowing access remains possible while Hermes is moving or stopped,
  -- the wallet is empty or admission is paused. Retired agents stay immutable.
  v_expands_reach := v_effective_reach and (
    not v_prev_effective_reach
    or v_contacts_budget > v_prev_contacts_budget
    or v_contact_cap > v_prev_contact_cap
  );
  v_enables_strangers := v_mode in ('anyone_requests', 'anyone_front_desk')
    and v_prev_mode in ('only_me', 'friends');

  if v_assistant_status <> 'active' then
    raise exception 'matrix_denied';
  end if;
  if v_expands_reach or v_enables_strangers then
    if v_rt_state <> 'active' or v_rt_desired <> 'running' then
      raise exception 'assistant_not_ready' using errcode = 'PT409';
    end if;
    if v_expands_reach and exists (
      select 1 from atum_private.audience_admission_stops where scope = 'contacts'
    ) then
      raise exception 'contacts_reach_paused' using errcode = 'PT503';
    end if;
    -- Existing stranger policies remain editable during a stop (0639 W0-5).
    if v_enables_strangers and exists (
      select 1 from atum_private.audience_admission_stops where scope = 'stranger'
    ) then
      raise exception 'stranger_admission_paused' using errcode = 'PT503';
    end if;
    if not atum_private.stranger_pool_funding_ready(p_owner, p_agent)
       or (v_expands_reach and coalesce((ledger._balances(p_owner)->>'available')::bigint, 0) <= 0) then
      raise exception 'funding_required' using errcode = 'PT409';
    end if;
  end if;

  -- Compute current month allocation under policy lock (§6.3 rule 5).
  select coalesce(sum(gc.monthly_micro_usd), 0)::bigint into v_row_alloc
    from atum_private.guest_contacts gc
   where gc.owner = p_owner
     and gc.agent = p_agent
     and gc.source = 'contacts'
     and (gc.enabled or gc.reach_closed_month = v_month);
  v_carry := case
    when v_existing.contacts_carry_month = v_month then coalesce(v_existing.contacts_carry_micro_usd, 0)
    else 0::bigint
  end;
  v_allocated := v_row_alloc + v_carry;

  -- Closing reach retains this month's allocation, including on the same policy write.
  if v_contacts_budget < v_allocated then
    raise exception 'budget_below_allocated'
      using errcode = 'PT409', detail = v_allocated::text;
  end if;

  if v_existing.agent is null then
    insert into atum_private.agent_public_access (
      agent, owner, audience_mode, public_discoverable, public_bio, public_greeting,
      stranger_monthly_micro_usd, stranger_daily_turns, stranger_max_monthly_visitors,
      payer_mode, contacts_reach, contact_monthly_micro_usd, contacts_monthly_budget_micro_usd,
      revision, updated_at
    ) values (
      p_agent, p_owner, v_mode, v_discoverable, v_bio, v_greeting,
      v_monthly, v_daily, v_max_visitors,
      'owner_capped', v_contacts_reach, v_contact_cap, v_contacts_budget,
      1, clock_timestamp()
    )
    -- S10 can materialize carry concurrently with the first policy write.
    on conflict (agent) do nothing
    returning * into v_row;
    if not found then
      raise exception 'matrix_conflict' using errcode = 'PT409';
    end if;
  else
    update atum_private.agent_public_access
       set audience_mode = v_mode,
           public_discoverable = v_discoverable,
           public_bio = v_bio,
           public_greeting = v_greeting,
           stranger_monthly_micro_usd = v_monthly,
           stranger_daily_turns = v_daily,
           stranger_max_monthly_visitors = v_max_visitors,
           contacts_reach = v_contacts_reach,
           contact_monthly_micro_usd = v_contact_cap,
           contacts_monthly_budget_micro_usd = v_contacts_budget,
           revision = revision + 1,
           updated_at = clock_timestamp()
     where agent = p_agent and owner = p_owner
    returning * into v_row;
  end if;

  -- Side effects on existing reach rows (§6.3 rules 2 & 4, §6.5).
  if v_prev_effective_reach and not v_effective_reach then
    -- Turning reach off or moving to only_me closes all enabled reach rows (keeping source = 'contacts').
    perform set_config('atum.guest_writer', 'reach', true);
    with closed as (
      update atum_private.guest_contacts
         set enabled = false,
             reach_closed_month = v_month,
             revision = revision + 1
       where owner = p_owner
         and agent = p_agent
         and source = 'contacts'
         and enabled = true
      returning id
    )
    select array_agg(id) into v_bumped_guests from closed;
    perform set_config('atum.guest_writer', '', true);
  elsif v_effective_reach then
    -- Rule 4: lowering per-contact cap lowers enabled reach rows above the new cap;
    -- source guard moves the difference to carry; closed rows are untouched.
    perform set_config('atum.guest_writer', 'reach', true);
    with lowered as (
      update atum_private.guest_contacts
         set monthly_micro_usd = v_contact_cap,
             revision = revision + 1
       where owner = p_owner
         and agent = p_agent
         and source = 'contacts'
         and enabled = true
         and monthly_micro_usd > v_contact_cap
      returning id
    )
    select array_agg(id) into v_bumped_guests from lowered;
    perform set_config('atum.guest_writer', '', true);
  end if;

  if v_bumped_guests is not null and cardinality(v_bumped_guests) > 0 then
    update atum_private.hermes_cap_outbox
       set revision = revision + 1
     where audience_type = 'guest'
       and audience_scope_id = any(v_bumped_guests);
  end if;

  -- Notify stranger_pool outbox when stranger mode or pool cap changes.
  if v_existing.agent is null
     or v_existing.audience_mode is distinct from v_row.audience_mode
     or v_existing.stranger_monthly_micro_usd is distinct from v_row.stranger_monthly_micro_usd then
    update atum_private.hermes_cap_outbox
       set revision = revision + 1
     where audience_type = 'stranger_pool'
       and audience_scope_id = p_agent;
  end if;

  -- Re-read updated policy row (in case source guard updated carry) and recompute display figures.
  select * into v_row
    from atum_private.agent_public_access
   where agent = p_agent and owner = p_owner;

  select coalesce(sum(gc.monthly_micro_usd), 0)::bigint into v_row_alloc
    from atum_private.guest_contacts gc
   where gc.owner = p_owner
     and gc.agent = p_agent
     and gc.source = 'contacts'
     and (gc.enabled or gc.reach_closed_month = v_month);
  v_carry := case
    when v_row.contacts_carry_month = v_month then coalesce(v_row.contacts_carry_micro_usd, 0)
    else 0::bigint
  end;
  v_allocated := v_row_alloc + v_carry;

  select coalesce(sum(greatest(0::bigint, coalesce((k.state->>'settled')::bigint, 0) - m.baseline)), 0)::bigint
    into v_contacts_spend
    from atum_private.guest_contacts gc
    join atum_private.hermes_usage_keys k
      on k.payer = p_owner
     and k.agent = p_agent
     and k.audience_type = 'guest'
     and k.audience_scope_id = gc.id
    join atum_private.guest_key_months m
      on m.key_hash = k.key_hash
     and m.month = v_month
   where gc.owner = p_owner
     and gc.agent = p_agent
     and gc.source = 'contacts';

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
    'contactsReach', v_row.contacts_reach,
    'contactMonthlyMicroUsd', v_row.contact_monthly_micro_usd,
    'contactsMonthlyBudgetMicroUsd', v_row.contacts_monthly_budget_micro_usd,
    'contactsAllocatedMicroUsd', v_allocated,
    'contactsSpendMicroUsd', v_contacts_spend,
    'revision', v_row.revision
  );
end $$;

-- 3.4 Replace 5-arg atum.public_agent_start_context:
-- Admits manual personal contacts under default Contacts-only ON when no
-- agent_public_access row exists, strictly enforcing active/running runtime,
-- stranger_pool_funding_ready (fail closed if unfunded), contacts admission stop,
-- sticky owner disable, blocklist, and personal-agent-only ownership.
create or replace function atum.public_agent_start_context(
  p_caller uuid,
  p_handle text,
  p_agent_mxid text,
  p_intro_note text,
  p_owner_mxid text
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
  v_has_access boolean := false;
  v_audience_mode text;
  v_contacts_reach boolean;
  v_guest atum_private.guest_contacts;
  v_existing atum_private.stranger_sessions;
  v_monthly_visitors integer;
  v_handle text := nullif(btrim(coalesce(p_handle, '')), '');
  v_agent_in text := nullif(btrim(coalesce(p_agent_mxid, '')), '');
  v_owner_in text := nullif(btrim(coalesce(p_owner_mxid, '')), '');
  v_intro text := nullif(btrim(coalesce(p_intro_note, '')), '');
  v_desired_state text;
  v_key_ready boolean;
begin
  if p_caller is null
     or ((v_handle is not null)::int + (v_agent_in is not null)::int + (v_owner_in is not null)::int) <> 1
     or (v_handle is not null and (length(v_handle) > 64 or v_handle !~ '^[A-Za-z0-9_.-]{1,64}$'))
     or (v_agent_in is not null and v_agent_in !~ '^@agent-[0-9a-f]{20}:[A-Za-z0-9.-]{1,253}(:[0-9]{1,5})?$')
     or (v_owner_in is not null and (v_owner_in !~ '^@[a-z0-9._=/-]{1,255}:atumplatform[.]com$' or v_owner_in ~ '^@(agent|app)-'))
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
      join atum_private.agent_runtime rt on rt.owner = m.owner and rt.agent = m.principal and rt.runtime = 'hermes' and rt.state = 'active' and rt.desired = 'running'
     where lower(al.handle) = lower(v_handle)
       and al.state = 'assigned'
       and m.issuer = 'https://auth.atumplatform.com/'
     limit 1;
  elsif v_agent_in is not null then
    select m.principal, m.owner, m.mas_user, m.matrix_user, m.issuer,
           coalesce(nullif(btrim(s.display_name), ''), 'Atum')
      into v_target_agent, v_target_owner, v_agent_mas_user, v_agent_mxid, v_issuer, v_assistant_name
      from atum.matrix_agents m
      join atum.principals ap on ap.id = m.principal and ap.kind = 'agent' and ap.state = 'active'
      join atum.principals op on op.id = m.owner and op.kind = 'human' and op.state = 'active'
      join atum.assistants s on s.principal = m.principal and s.owner_principal = m.owner and s.status = 'active'
      join atum_private.agent_runtime rt on rt.owner = m.owner and rt.agent = m.principal and rt.runtime = 'hermes' and rt.state = 'active' and rt.desired = 'running'
     where m.matrix_user = v_agent_in
       and m.app_id is null
       and m.issuer = 'https://auth.atumplatform.com/'
     limit 1;
  else
    -- Primary assistant selector by owner MXID (§6.7, 0603:6).
    select m.principal, m.owner, m.mas_user, m.matrix_user, m.issuer,
           coalesce(nullif(btrim(s.display_name), ''), 'Atum')
      into v_target_agent, v_target_owner, v_agent_mas_user, v_agent_mxid, v_issuer, v_assistant_name
      from atum_private.human_matrix_users oh
      join atum.principals op on op.id = oh.principal and op.kind = 'human' and op.state = 'active'
      join atum.assistants s on s.owner_principal = op.id and s.is_default = true and s.status = 'active'
      join atum.principals ap on ap.id = s.principal and ap.kind = 'agent' and ap.state = 'active'
      join atum.matrix_agents m on m.principal = s.principal and m.owner = op.id and m.app_id is null and m.issuer = oh.issuer
      join atum_private.agent_runtime rt on rt.owner = op.id and rt.agent = s.principal and rt.runtime = 'hermes' and rt.state = 'active' and rt.desired = 'running'
     where oh.matrix_user = v_owner_in
       and oh.issuer = 'https://auth.atumplatform.com/'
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
       and (b.visitor_principal = p_caller or b.visitor_mxid = v_caller_mxid)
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

  -- 1. Existing enabled friend contact (owner-made or reach).
  select * into v_guest
    from atum_private.guest_contacts gc
   where gc.owner = v_target_owner
     and gc.agent = v_target_agent
     and gc.mxid = v_caller_mxid
     and gc.enabled = true
   limit 1;
  if found then
    -- A reused Contacts room still goes through the Shell reach gate and
    -- the locked bind. Owner-made friends remain independent of Contacts.
    if v_guest.source = 'contacts' then
      if exists (
        select 1 from atum_private.audience_admission_stops where scope = 'contacts'
      ) then
        raise exception 'contacts_reach_paused' using errcode = 'PT503';
      end if;
      if not atum_private.stranger_pool_funding_ready(v_target_owner, v_target_agent)
         or not exists (
           select 1 from atum_private.personal_contacts
            where owner = v_target_owner and subject = p_caller and origin = 'manual'
         ) or exists (
           select 1 from atum_private.agent_public_access
            where agent = v_target_agent and owner = v_target_owner
              and (audience_mode = 'only_me' or not contacts_reach)
         ) then
        raise exception 'public_agent_unavailable' using errcode = '42501';
      end if;
    end if;

    select exists (
      select 1
        from atum_private.hermes_usage_keys k
       where k.payer = v_target_owner
         and k.agent = v_target_agent
         and k.audience_type = 'guest'
         and k.audience_scope_id = v_guest.id
         and (k.state->>'final')::boolean is not true
    ) into v_key_ready;

    return jsonb_build_object(
      'accessKind', case when v_guest.source = 'contacts' then 'contact' else 'friend' end,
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
      'desiredState', case when v_guest.source = 'contacts' and not v_key_ready then 'preparing' else 'active' end,
      'existingRoom', v_guest.room,
      'existingSessionId', null,
      'publicGreeting', null
    );
  end if;

  select * into v_access
    from atum_private.agent_public_access a
   where a.agent = v_target_agent and a.owner = v_target_owner;

  v_has_access := found;
  v_audience_mode := case when v_has_access then v_access.audience_mode else 'friends' end;
  v_contacts_reach := case when v_has_access then v_access.contacts_reach else true end;

  if v_audience_mode = 'only_me' then
    raise exception 'public_agent_unavailable' using errcode = '42501';
  end if;

  -- 2. Contact reach branch (§6.2, §6.7, 0654 default-ON; OD-7 = No: origin = 'manual' required).
  -- Placed AFTER existing-friend return and BEFORE both friends_only and existing-session return.
  if v_contacts_reach
     and exists (
       select 1
         from atum_private.personal_contacts pc
        where pc.owner = v_target_owner
          and pc.subject = p_caller
          and pc.origin = 'manual'
     ) then
    if exists (
      select 1 from atum_private.audience_admission_stops where scope = 'contacts'
    ) then
      if v_audience_mode = 'friends' then
        raise exception 'contacts_reach_paused' using errcode = 'PT503';
      end if;
    elsif not atum_private.stranger_pool_funding_ready(v_target_owner, v_target_agent) then
      -- Fail closed when owner is unfunded or under payer stop (zero balance oracle).
      if v_audience_mode = 'friends' then
        raise exception 'public_agent_unavailable' using errcode = '42501';
      end if;
    else
      -- Explicit owner disable is sticky (§6.4, R-23).
      if exists (
        select 1
          from atum_private.guest_contacts gc
         where gc.owner = v_target_owner
           and gc.agent = v_target_agent
           and gc.mxid = v_caller_mxid
           and gc.source = 'owner'
           and gc.enabled = false
      ) then
        raise exception 'friends_only' using errcode = '42501';
      end if;

      select * into v_existing
        from atum_private.stranger_sessions s
       where s.agent = v_target_agent
         and s.visitor_principal = p_caller
         and s.state in ('pending_approval', 'active');

      return jsonb_build_object(
        'accessKind', 'contact',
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
        'audienceMode', v_audience_mode,
        'desiredState', 'preparing',
        'existingRoom', v_existing.room,
        'existingSessionId', v_existing.id,
        'publicGreeting', null
      );
    end if;
  end if;

  if v_audience_mode = 'friends' then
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

-- 3.5 Replace atum.contact_reach_bind:
-- Admits manual personal contacts when no agent_public_access row exists using default
-- Contacts-only ON caps ($0.50/contact, $10/month total) while strictly enforcing
-- stranger_pool_funding_ready, contacts admission stop, active/running runtime,
-- sticky owner disable, blocklist, and exact §6.5 lock order.
create or replace function atum.contact_reach_bind(
  p_caller uuid,
  p_agent uuid,
  p_room text
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_owner uuid;
  v_issuer text;
  v_assistant_name text;
  v_first_p uuid;
  v_second_p uuid;
  v_caller_mxid text;
  v_owner_mxid text;
  v_owner_name text;
  v_access atum_private.agent_public_access;
  v_has_access boolean := false;
  v_audience_mode text;
  v_contacts_reach boolean;
  v_contact_cap bigint;
  v_contacts_budget bigint;
  v_guest atum_private.guest_contacts;
  v_session atum_private.stranger_sessions;
  v_month date := date_trunc('month', clock_timestamp() at time zone 'UTC')::date;
  v_target_room text;
  v_promote_session boolean := false;
  v_row_alloc bigint := 0;
  v_carry bigint := 0;
  v_allocated bigint := 0;
  v_old_contrib bigint := 0;
  v_new_cap bigint := 0;
  v_delta bigint := 0;
  v_key_ready boolean := false;
begin
  if p_caller is null or p_agent is null
     or p_room is null or p_room !~ '^![^[:space:],]{1,255}:[^[:space:],]{1,255}$' then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  select m.owner, m.issuer, coalesce(nullif(btrim(s.display_name), ''), 'Atum')
    into v_owner, v_issuer, v_assistant_name
    from atum.matrix_agents m
    join atum.assistants s on s.principal = m.principal and s.owner_principal = m.owner
   where m.principal = p_agent
     and m.app_id is null
     and m.issuer = 'https://auth.atumplatform.com/'
   limit 1;
  if v_owner is null then
    raise exception 'public_agent_unavailable' using errcode = '42501';
  end if;
  if v_owner = p_caller then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  -- Lock 1: owner-visitor advisory lock.
  perform pg_advisory_xact_lock(
    hashtextextended('atum.owner-visitor:' || v_owner::text || ':' || p_caller::text, 0)
  );

  -- Lock 2: both human principals FOR SHARE NOWAIT in ascending id order.
  v_first_p := least(v_owner, p_caller);
  v_second_p := greatest(v_owner, p_caller);
  perform 1
    from atum.principals
   where id in (v_first_p, v_second_p)
   order by id
     for share nowait;

  if (
    select count(*)
      from atum.principals
     where id in (v_first_p, v_second_p)
       and kind = 'human'
       and state = 'active'
  ) <> 2 then
    raise exception 'public_agent_unavailable' using errcode = '42501';
  end if;

  perform 1
    from atum.principals
   where id = p_agent and kind = 'agent' and state = 'active'
     for share;
  if not found then
    raise exception 'public_agent_unavailable' using errcode = '42501';
  end if;

  select h.matrix_user into v_caller_mxid
    from atum_private.human_matrix_users h
    join atum.principal_identities pi
      on pi.principal = h.principal and pi.issuer = h.issuer and pi.subject = h.mas_user
   where h.principal = p_caller
     and h.issuer = v_issuer
     and h.matrix_user ~ '^@[a-z0-9._=/-]{1,255}:atumplatform[.]com$'
     and h.matrix_user !~ '^@(agent|app)-'
   limit 1;
  if v_caller_mxid is null then
    raise exception 'matrix_denied';
  end if;

  -- Re-read block table after acquiring owner-visitor lock (§6.5).
  if exists (
    select 1 from atum_private.agent_stranger_blocks b
     where b.owner = v_owner
       and (b.agent is null or b.agent = p_agent)
       and (b.visitor_principal = p_caller or b.visitor_mxid = v_caller_mxid)
  ) then
    raise exception 'public_agent_unavailable' using errcode = '42501';
  end if;

  -- Lock 3: lifecycle fence on assistant & runtime rows FOR SHARE (§6.5).
  perform 1
    from atum.assistants
   where owner_principal = v_owner
     and principal = p_agent
     and status = 'active'
     for share;
  if not found then
    raise exception 'public_agent_unavailable' using errcode = '42501';
  end if;

  perform 1
    from atum_private.agent_runtime
   where owner = v_owner
     and agent = p_agent
     and runtime = 'hermes'
     and state = 'active'
     and desired = 'running'
     for share;
  if not found then
    raise exception 'public_agent_unavailable' using errcode = '42501';
  end if;

  -- Lock 4: policy advisory lock.
  perform pg_advisory_xact_lock(
    hashtextextended('atum.agent-public-access:' || p_agent::text, 0)
  );

  if exists (
    select 1 from atum_private.audience_admission_stops
     where scope = 'contacts'
  ) then
    raise exception 'contacts_reach_paused' using errcode = 'PT503';
  end if;

  -- S10 locks a surviving owner's book before their policies. Match that order
  -- even when the bind is for a different contact of the same owner.
  perform 1
    from atum_private.personal_contact_books
   where owner = v_owner
     for share;
  if not found then
    raise exception 'friends_only' using errcode = '42501';
  end if;

  -- Lock 5: the policy row and allocation are now stable through the bind.
  -- Absent row resolves to default Contacts-only ON ($0.50/contact, $10/month total).
  select * into v_access
    from atum_private.agent_public_access
   where agent = p_agent and owner = v_owner
     for update;

  v_has_access := found;
  v_audience_mode := case when v_has_access then v_access.audience_mode else 'friends' end;
  v_contacts_reach := case when v_has_access then v_access.contacts_reach else true end;
  v_contact_cap := case when v_has_access then v_access.contact_monthly_micro_usd else 500000::bigint end;
  v_contacts_budget := case when v_has_access then v_access.contacts_monthly_budget_micro_usd else 10000000::bigint end;

  if v_audience_mode = 'only_me' then
    raise exception 'public_agent_unavailable' using errcode = '42501';
  end if;
  if not v_contacts_reach then
    raise exception 'friends_only' using errcode = '42501';
  end if;
  -- Fail closed when owner is unfunded or under payer stop — never overspend.
  if not atum_private.stranger_pool_funding_ready(v_owner, p_agent) then
    raise exception 'public_agent_unavailable' using errcode = '42501';
  end if;

  select h.matrix_user into v_owner_mxid
    from atum_private.human_matrix_users h
   where h.principal = v_owner and h.issuer = v_issuer
   limit 1;
  v_owner_name := atum_private.guest_owner_display_name(v_owner, v_owner_mxid);

  -- Verify the manual contact while holding the book (§6.2, OD-7 = No).
  perform 1
    from atum_private.personal_contacts pc
   where pc.owner = v_owner
     and pc.subject = p_caller
     and pc.origin = 'manual';
  if not found then
    raise exception 'friends_only' using errcode = '42501';
  end if;

  -- Lock 6: guest row FOR UPDATE, then stranger session FOR UPDATE (§6.5).
  select * into v_guest
    from atum_private.guest_contacts gc
   where gc.agent = p_agent and gc.mxid = v_caller_mxid
     for update;

  select * into v_session
    from atum_private.stranger_sessions ss
   where ss.agent = p_agent and ss.visitor_principal = p_caller
     for update;

  -- §6.4 six-cell transition table.
  if v_guest.id is not null and v_guest.source = 'owner' then
    if v_guest.enabled then
      return jsonb_build_object(
        'bindAs', 'contact',
        'room', v_guest.room,
        'state', 'active',
        'sessionId', null,
        'created', false,
        'promotedFromSession', false,
        'attribution', jsonb_build_object(
          'ownerMxid', v_owner_mxid,
          'ownerDisplayName', v_owner_name,
          'assistantDisplayName', v_assistant_name,
          'kind', 'assistant'
        )
      );
    else
      -- Explicit owner disable is sticky (§6.4, R-23).
      raise exception 'friends_only' using errcode = '42501';
    end if;
  end if;

  if v_guest.id is not null and v_guest.source = 'contacts' and v_guest.enabled then
    select exists (
      select 1
        from atum_private.hermes_usage_keys k
       where k.payer = v_owner
         and k.agent = p_agent
         and k.audience_type = 'guest'
         and k.audience_scope_id = v_guest.id
         and (k.state->>'final')::boolean is not true
    ) into v_key_ready;

    return jsonb_build_object(
      'bindAs', 'contact',
      'room', v_guest.room,
      'state', case when v_key_ready then 'active' else 'preparing' end,
      'sessionId', null,
      'created', false,
      'promotedFromSession', false,
      'attribution', jsonb_build_object(
        'ownerMxid', v_owner_mxid,
        'ownerDisplayName', v_owner_name,
        'assistantDisplayName', v_assistant_name,
        'kind', 'assistant'
      )
    );
  end if;

  -- §6.4 Rev 3 (R-25, R-25a, R-29): if a pending_approval or active stranger session exists
  -- in room S, bind the guest row to S and promote the session to promoted_guest.
  if v_session.id is not null and v_session.state in ('pending_approval', 'active') then
    v_target_room := v_session.room;
    v_promote_session := true;
  else
    v_target_room := p_room;
    v_promote_session := false;
  end if;

  -- Check monthly ceiling under policy lock (§6.3 rules 0, 1).
  select coalesce(sum(gc.monthly_micro_usd), 0)::bigint into v_row_alloc
    from atum_private.guest_contacts gc
   where gc.owner = v_owner
     and gc.agent = p_agent
     and gc.source = 'contacts'
     and (gc.enabled or gc.reach_closed_month = v_month);
  v_carry := case
    when v_has_access and v_access.contacts_carry_month = v_month
      then coalesce(v_access.contacts_carry_micro_usd, 0)
    else 0::bigint
  end;
  v_allocated := v_row_alloc + v_carry;

  v_old_contrib := case
    when v_guest.id is not null and v_guest.reach_closed_month = v_month
      then v_guest.monthly_micro_usd
    else 0::bigint
  end;
  v_new_cap := v_contact_cap;
  v_delta := greatest(0::bigint, v_new_cap - v_old_contrib);

  if v_allocated + v_delta > v_contacts_budget then
    raise exception 'contacts_budget_exhausted' using errcode = 'PT429', detail = '3600';
  end if;

  perform set_config('atum.guest_writer', 'reach', true);
  if v_guest.id is null then
    insert into atum_private.guest_contacts (
      owner, agent, mxid, room, enabled, monthly_micro_usd, source, reach_closed_month
    ) values (
      v_owner, p_agent, v_caller_mxid, v_target_room, true, v_new_cap, 'contacts', null
    )
    returning * into v_guest;
  else
    update atum_private.guest_contacts
       set room = v_target_room,
           enabled = true,
           monthly_micro_usd = v_new_cap,
           reach_closed_month = null,
           intro_event = case when room = v_target_room then intro_event else null end,
           intro_sent_at = case when room = v_target_room then intro_sent_at else null end,
           revision = revision + 1
     where id = v_guest.id
    returning * into v_guest;

    update atum_private.hermes_cap_outbox
       set revision = revision + 1
     where audience_type = 'guest' and audience_scope_id = v_guest.id;
  end if;
  perform set_config('atum.guest_writer', '', true);

  if v_promote_session then
    update atum_private.stranger_sessions
       set state = 'promoted_guest',
           revision = revision + 1,
           revoked_at = null,
           last_activity_at = clock_timestamp()
     where id = v_session.id;
  end if;

  select exists (
    select 1
      from atum_private.hermes_usage_keys k
     where k.payer = v_owner
       and k.agent = p_agent
       and k.audience_type = 'guest'
       and k.audience_scope_id = v_guest.id
       and (k.state->>'final')::boolean is not true
  ) into v_key_ready;

  return jsonb_build_object(
    'bindAs', 'contact',
    'room', v_guest.room,
    'state', case when v_key_ready then 'active' else 'preparing' end,
    'sessionId', null,
    'created', true,
    'promotedFromSession', v_promote_session,
    'attribution', jsonb_build_object(
      'ownerMxid', v_owner_mxid,
      'ownerDisplayName', v_owner_name,
      'assistantDisplayName', v_assistant_name,
      'kind', 'assistant'
    )
  );
end $$;

-- 3.6 Replace atum.invite_guard_agent_policies():
-- 'anyone' permits brokered invitations. Context and bind authorize visitors.
-- Materializing carry must not bypass the Contacts readiness checks.
create or replace function atum.invite_guard_agent_policies() returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  with policies as (
    select a.matrix_user,
      case
        when apa.audience_mode in ('anyone_requests', 'anyone_front_desk')
          and not exists (
            select 1 from atum_private.audience_admission_stops where scope = 'stranger'
          ) then 'anyone'
        when coalesce(apa.contacts_reach, true)
          and not exists (
            select 1 from atum_private.audience_admission_stops where scope = 'contacts'
          )
          and exists (
            select 1 from atum_private.agent_runtime rt
             where rt.owner = a.owner and rt.agent = a.principal
               and rt.runtime = 'hermes' and rt.state = 'active' and rt.desired = 'running'
          )
          and atum_private.stranger_pool_funding_ready(a.owner, a.principal) then 'anyone'
        when apa.audience_mode = 'friends' and not exists (
          select 1 from atum_private.audience_admission_stops where scope = 'stranger'
        ) then 'friends'
      end as policy
    from atum.matrix_agents a
    left join atum_private.agent_public_access apa
      on apa.agent = a.principal and apa.owner = a.owner
    join atum.principals participant on participant.id = a.principal
    where a.issuer = 'https://auth.atumplatform.com/'
      and a.matrix_user ~ '^@agent-[0-9a-f]{20}:atumplatform[.]com$'
      and a.app_id is null
      and participant.kind = 'agent' and participant.state = 'active'
      and exists (
        select 1 from atum.assistants s
         where s.principal = a.principal and s.owner_principal = a.owner and s.status = 'active'
      )
      and exists (
        select 1 from atum.principals p
         where p.id = a.owner and p.kind = 'human' and p.state = 'active'
      )
      and coalesce(apa.audience_mode, 'friends') <> 'only_me'
  )
  select coalesce(jsonb_object_agg(matrix_user, policy order by matrix_user), '{}'::jsonb)
    from policies where policy is not null
$$;

-- Preserve 0643's R-28 friend result and ACLs. Change only the reuse check.
do $bind$
declare
  fn regprocedure := 'atum.public_agent_start_bind(uuid,uuid,text,text)'::regprocedure;
begin
  execute replace(pg_get_functiondef(fn), $old$  if found then
    select exists (
      select 1
        from atum_private.hermes_usage_keys k$old$, $new$  if found then
    -- R-28: recheck live Contacts admission before reusing the winning room.
    if v_guest.source = 'contacts' then
      perform atum.public_agent_start_context(
        p_caller, null, (select m.matrix_user from atum.matrix_agents m
          where m.principal = p_agent and m.issuer = v_issuer), null, null
      );
    end if;
    select exists (
      select 1
        from atum_private.hermes_usage_keys k$new$);
  if (select md5(prosrc) from pg_catalog.pg_proc where oid = fn) is distinct from 'f57fd72270c4e614bd0960c34a8f4358' then
    raise exception '0654 public_agent_start_bind body mismatch';
  end if;
end $bind$;

-- ── 4. Least-privilege ACLs (exact 0643 parity; zero client table grants) ────

revoke all on function
  atum_private.agent_contacts_add_carry(uuid, uuid, date, bigint)
from public, anon, authenticated, service_role, atum_ratelimit_preparer, ledger_service, atum_drive_ingress;

revoke all on function
  atum.agent_public_access_read(uuid, uuid),
  atum.agent_public_access_write(uuid, uuid, bigint, jsonb),
  atum.public_agent_start_context(uuid, text, text, text, text),
  atum.contact_reach_bind(uuid, uuid, text)
from public, anon, authenticated, service_role, atum_ratelimit_preparer, ledger_service, atum_drive_ingress;

grant execute on function
  atum.agent_public_access_read(uuid, uuid),
  atum.agent_public_access_write(uuid, uuid, bigint, jsonb),
  atum.public_agent_start_context(uuid, text, text, text, text),
  atum.contact_reach_bind(uuid, uuid, text)
to service_role;

revoke all on function
  atum.invite_guard_agent_policies()
from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

grant execute on function
  atum.invite_guard_agent_policies()
to atum_ratelimit_preparer;

notify pgrst, 'reload schema';
commit;
