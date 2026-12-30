-- Wave W2 (Migration R / 0643): Track 2A "My contacts can message my assistant".
-- Plan: plan-contacts-discovery-and-reachability-v1-20261213.md (§6.1–§6.7, §7.1–§7.2, §10, §12; Astra R3 SHIP).
-- Owner Decisions (18:02 ICT ruling):
--   - OD-2 = Yes (explicit reach toggle authorizes reach turns within strict per-sender & monthly caps;
--     no agent_managed_selections affirmation clause).
--   - OD-6 = US$0.50 per contact (500,000 micro-USD), US$10/month total (10,000,000 micro-USD) defaults.
--   - OD-7 = No (invite-origin contacts without Keep are NOT eligible for reach; origin = 'manual' required).
--
-- Two-layer design (§12):
--   Data layer (preserved across standard down -> re-up so reach provenance & current-month carry
--   never revert or vanish):
--     - atum_private.agent_public_access: contacts_reach, contact_monthly_micro_usd,
--       contacts_monthly_budget_micro_usd, contacts_carry_month, contacts_carry_micro_usd + checks
--       (NO check tying contacts_reach to audience_mode so retirement -> only_me never fails).
--     - atum_private.guest_contacts: source ('owner' | 'contacts'), reach_closed_month.
--     - atum_private.agent_contacts_add_carry(uuid, uuid, date, bigint)
--     - atum_private.guest_contacts_source_guard() BEFORE INSERT OR UPDATE OR DELETE trigger
--       implementing §6.3 Rule 0 (monotonic within-month allocation) and §6.4 transition table.
--   Behavior layer (dropped/restored by standard down; re-installed cleanly on re-up):
--     - atum_private.contacts_close_reach_on_remove() AFTER DELETE trigger on personal_contacts
--     - atum.contact_reach_bind(uuid, uuid, text)
--     - atum.contact_reach_unbind(uuid, uuid, text)
--     - atum.agent_contact_block(uuid, uuid, text, boolean)
--     - atum.public_agent_start_context(uuid, text, text, text, text) (p_owner_mxid selector)
--     - Replaced (md5-guarded): guest_usage_ceiling, guest_contact_bind_intro,
--       agent_public_access_read, agent_public_access_write, agent_stranger_approve,
--       agent_stranger_block, public_agent_start_context (4-arg), public_agent_start_bind,
--       invite_guard_agent_policies.
--
-- Rollbacks:
--   Standard (behavior-only): supabase/rollbacks/0643_contacts_agent_reach_v1.down.sql
--   Data drop (provenance):   supabase/rollbacks/0643_contacts_agent_reach_v1.data-drop.sql
begin;
set local lock_timeout = '5s';

-- ── 1. Predecessor & re-apply guard ──────────────────────────────────────────

do $guard$
declare
  v_pred record;
  v_actual text;
  v_has_source boolean;
  v_has_closed_month boolean;
  v_has_reach_cols boolean;
  v_has_guard_fn boolean;
  v_guard_md5 text;
  c_0643_guard_md5 constant text := '1fed5ce03d3542cb7cfec501f4cbf08a';
begin
  -- Migration P (0639) and Migration C (0640) must be installed before R (0643).
  if to_regclass('atum_private.audience_admission_stops') is null
     or to_regprocedure('atum.audience_admission_stop_set(text,boolean,text)') is null then
    raise exception '0643 predecessor missing: migration P (0639) is required';
  end if;

  if to_regclass('atum_private.personal_contacts') is null
     or to_regclass('atum_private.personal_contact_books') is null
     or to_regclass('atum_private.personal_contact_removals') is null
     or not exists (
       select 1
         from pg_catalog.pg_attribute
        where attrelid = 'atum_private.personal_contacts'::regclass
          and attname = 'origin'
          and not attisdropped
     )
     or to_regprocedure('atum.contact_keep(uuid,uuid,bigint,text)') is null then
    raise exception '0643 predecessor missing: migration C (0640) is required';
  end if;

  if to_regprocedure('atum.contact_reach_bind(uuid,uuid,text)') is not null
     or to_regprocedure('atum.contact_reach_unbind(uuid,uuid,text)') is not null
     or to_regprocedure('atum.agent_contact_block(uuid,uuid,text,boolean)') is not null
     or to_regprocedure('atum.public_agent_start_context(uuid,text,text,text,text)') is not null then
    raise exception '0643 behavior already installed';
  end if;

  -- Verify all 9 replaced predecessor functions match exact live md5(prosrc).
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
      raise exception '0643 predecessor drift on % (expected %, got %)',
        v_pred.signature, v_pred.expected_md5, coalesce(v_actual, '<missing>');
    end if;
  end loop;

  -- Check data layer state: either completely absent (fresh install) or completely intact
  -- (re-apply after standard behavior-only down).
  select exists (
    select 1 from pg_catalog.pg_attribute
     where attrelid = 'atum_private.guest_contacts'::regclass
       and attname = 'source' and not attisdropped
  ) into v_has_source;

  select exists (
    select 1 from pg_catalog.pg_attribute
     where attrelid = 'atum_private.guest_contacts'::regclass
       and attname = 'reach_closed_month' and not attisdropped
  ) into v_has_closed_month;

  select (
    select count(*)
      from pg_catalog.pg_attribute
     where attrelid = 'atum_private.agent_public_access'::regclass
       and attname in (
         'contacts_reach',
         'contact_monthly_micro_usd',
         'contacts_monthly_budget_micro_usd',
         'contacts_carry_month',
         'contacts_carry_micro_usd'
       )
       and not attisdropped
  ) = 5 into v_has_reach_cols;

  v_has_guard_fn := to_regprocedure('atum_private.guest_contacts_source_guard()') is not null;

  if not v_has_source and not v_has_closed_month and not v_has_reach_cols and not v_has_guard_fn then
    -- Fresh install.
    null;
  elsif v_has_source and v_has_closed_month and v_has_reach_cols and v_has_guard_fn then
    -- Re-apply after standard down: verify retained source guard did not drift.
    select md5(prosrc) into v_guard_md5
      from pg_catalog.pg_proc
     where oid = to_regprocedure('atum_private.guest_contacts_source_guard()');
    if v_guard_md5 is distinct from c_0643_guard_md5 then
      raise exception '0643 re-apply drift on atum_private.guest_contacts_source_guard() (expected %, got %)',
        c_0643_guard_md5, coalesce(v_guard_md5, '<missing>');
    end if;
  else
    raise exception '0643 partial data layer drift (source=%, closed_month=%, reach_cols=%, guard_fn=%)',
      v_has_source, v_has_closed_month, v_has_reach_cols, v_has_guard_fn;
  end if;
end $guard$;

-- ── 2. Data layer (idempotent across standard down -> re-up) ─────────────────

alter table atum_private.agent_public_access
  add column if not exists contacts_reach boolean not null default false,
  add column if not exists contact_monthly_micro_usd bigint not null default 500000,
  add column if not exists contacts_monthly_budget_micro_usd bigint not null default 10000000,
  add column if not exists contacts_carry_month date,
  add column if not exists contacts_carry_micro_usd bigint not null default 0;

do $access_constraints$
begin
  if not exists (
    select 1 from pg_catalog.pg_constraint
     where conrelid = 'atum_private.agent_public_access'::regclass
       and conname = 'agent_public_access_contact_monthly_check'
  ) then
    alter table atum_private.agent_public_access
      add constraint agent_public_access_contact_monthly_check
      check (contact_monthly_micro_usd between 0 and 10000000);
  end if;

  if not exists (
    select 1 from pg_catalog.pg_constraint
     where conrelid = 'atum_private.agent_public_access'::regclass
       and conname = 'agent_public_access_contacts_budget_check'
  ) then
    alter table atum_private.agent_public_access
      add constraint agent_public_access_contacts_budget_check
      check (contacts_monthly_budget_micro_usd between 0 and 50000000);
  end if;

  if not exists (
    select 1 from pg_catalog.pg_constraint
     where conrelid = 'atum_private.agent_public_access'::regclass
       and conname = 'agent_public_access_contacts_reach_caps_check'
  ) then
    -- §6.1: NO check tying contacts_reach to audience_mode so retirement -> only_me never fails.
    alter table atum_private.agent_public_access
      add constraint agent_public_access_contacts_reach_caps_check
      check (
        not contacts_reach
        or (
          contact_monthly_micro_usd >= 1
          and contacts_monthly_budget_micro_usd >= contact_monthly_micro_usd
        )
      );
  end if;

  if not exists (
    select 1 from pg_catalog.pg_constraint
     where conrelid = 'atum_private.agent_public_access'::regclass
       and conname = 'agent_public_access_contacts_carry_check'
  ) then
    alter table atum_private.agent_public_access
      add constraint agent_public_access_contacts_carry_check
      check (
        contacts_carry_micro_usd >= 0
        and (contacts_carry_month is not null or contacts_carry_micro_usd = 0)
      );
  end if;
end $access_constraints$;

alter table atum_private.guest_contacts
  add column if not exists source text not null default 'owner',
  add column if not exists reach_closed_month date;

do $guest_constraints$
begin
  if not exists (
    select 1 from pg_catalog.pg_constraint
     where conrelid = 'atum_private.guest_contacts'::regclass
       and conname = 'guest_contacts_source_check'
  ) then
    alter table atum_private.guest_contacts
      add constraint guest_contacts_source_check
      check (source in ('owner', 'contacts'));
  end if;
end $guest_constraints$;

-- Identity-free carry accumulator for current UTC month (§6.3 rules 0, 3, 4, 10).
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
end $$;

-- Server-owned source guard & Rule 0 monotonic monthly allocation trigger (§6.3, §6.4).
-- Retained across standard down so non-reach writers never drop provenance or lose carry.
create or replace function atum_private.guest_contacts_source_guard() returns trigger
language plpgsql set search_path = pg_catalog, pg_temp as $$
declare
  v_month date := date_trunc('month', clock_timestamp() at time zone 'UTC')::date;
  v_writer text := coalesce(current_setting('atum.guest_writer', true), '');
  v_is_reach boolean := v_writer in ('reach', 'reach_unbind');
  v_is_unbind boolean := v_writer = 'reach_unbind';
  v_old_contrib bigint := 0;
  v_new_contrib bigint := 0;
  v_authority_changed boolean := false;
begin
  if tg_op = 'INSERT' then
    if not v_is_reach then
      new.source := 'owner';
      new.reach_closed_month := null;
    else
      if new.source = 'contacts' and v_writer <> 'reach' then
        raise exception 'matrix_denied';
      end if;
    end if;
    return new;
  end if;

  v_old_contrib := case
    when old.source = 'contacts' and (old.enabled or old.reach_closed_month = v_month)
      then old.monthly_micro_usd
    else 0::bigint
  end;

  if tg_op = 'DELETE' then
    if v_old_contrib > 0 then
      perform atum_private.agent_contacts_add_carry(old.owner, old.agent, v_month, v_old_contrib);
    end if;
    return old;
  end if;

  -- TG_OP = 'UPDATE'
  v_authority_changed :=
    new.enabled is distinct from old.enabled
    or new.room is distinct from old.room
    or new.monthly_micro_usd is distinct from old.monthly_micro_usd
    or new.revision is distinct from old.revision;

  if not v_is_reach then
    if old.source = 'owner' then
      -- Non-reach writers can never turn an owner row into a contacts row.
      new.source := 'owner';
      new.reach_closed_month := null;
    elsif v_authority_changed then
      -- Any authority write by a non-reach writer converts contacts -> owner and carries contribution.
      new.source := 'owner';
      new.reach_closed_month := null;
      if v_old_contrib > 0 then
        perform atum_private.agent_contacts_add_carry(old.owner, old.agent, v_month, v_old_contrib);
      end if;
    else
      -- Metadata-only update (e.g. intro_event / intro_sent_at receipt): leave source & carry untouched.
      new.source := old.source;
      new.reach_closed_month := old.reach_closed_month;
    end if;
    return new;
  end if;

  -- Marked reach writer.
  v_new_contrib := case
    when new.source = 'contacts' and (new.enabled or new.reach_closed_month = v_month)
      then new.monthly_micro_usd
    else 0::bigint
  end;

  if v_new_contrib < v_old_contrib then
    -- Rule 9: contact_reach_unbind may release an unused allocation ONLY when zero guest_events exist.
    if v_is_unbind
       and not new.enabled
       and new.reach_closed_month is null
       and not exists (
         select 1 from atum_private.guest_events e where e.contact = old.id
       ) then
      null;
    else
      perform atum_private.agent_contacts_add_carry(
        old.owner, old.agent, v_month, v_old_contrib - v_new_contrib
      );
    end if;
  elsif v_new_contrib > v_old_contrib then
    if v_writer <> 'reach' then
      raise exception 'matrix_denied';
    end if;
  end if;

  return new;
end $$;

create or replace trigger guest_contacts_source_guard
  before insert or update or delete on atum_private.guest_contacts
  for each row execute function atum_private.guest_contacts_source_guard();

-- ── 3. Behavior layer (dropped/restored by standard down) ────────────────────

-- Contact removal trigger (§6.5, §10.3): closes reach rows keeping source = 'contacts' and
-- stamping reach_closed_month = current UTC month (non-recycling rule 2). Tolerates finding none
-- during S10 erasure after owner/visitor guest_contacts are already deleted.
create or replace function atum_private.contacts_close_reach_on_remove() returns trigger
language plpgsql set search_path = pg_catalog, pg_temp as $$
declare
  v_subject_mxid text;
  v_month date := date_trunc('month', clock_timestamp() at time zone 'UTC')::date;
  v_closed_ids uuid[];
begin
  -- During S10 erasure, 0573 + 0610 delete guest_contacts (bumping outbox and carrying via BEFORE DELETE).
  if coalesce(current_setting('atum.s10_erasing', true), '') = 'on' then
    return old;
  end if;

  select h.matrix_user into v_subject_mxid
    from atum_private.human_matrix_users h
   where h.principal = old.subject
     and h.issuer = 'https://auth.atumplatform.com/'
   limit 1;

  if v_subject_mxid is null then
    return old;
  end if;

  perform set_config('atum.guest_writer', 'reach', true);
  with closed as (
    update atum_private.guest_contacts
       set enabled = false,
           reach_closed_month = v_month,
           revision = revision + 1
     where owner = old.owner
       and mxid = v_subject_mxid
       and source = 'contacts'
       and enabled = true
    returning id
  )
  select array_agg(id) into v_closed_ids from closed;
  perform set_config('atum.guest_writer', '', true);

  if v_closed_ids is not null and cardinality(v_closed_ids) > 0 then
    update atum_private.hermes_cap_outbox
       set revision = revision + 1
     where audience_type = 'guest'
       and audience_scope_id = any(v_closed_ids);
  end if;

  return old;
end $$;

create or replace trigger personal_contacts_close_reach_on_remove
  after delete on atum_private.personal_contacts
  for each row execute function atum_private.contacts_close_reach_on_remove();

-- 3.1 Replace atum.guest_usage_ceiling (§6.3 rule 6, §7.1, §7.2; OD-2 = Yes).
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
  -- Reach-only admission checks (§6.3 rule 6, §7.2; OD-2 = Yes so no managed affirmation clause):
  -- Owner-made friends (source = 'owner') are never affected by contacts stop or rule 6.
  if c.source = 'contacts' then
    if exists (
      select 1 from atum_private.audience_admission_stops s
       where s.scope = 'contacts'
    ) then
      return null;
    end if;
    if exists (
      select 1
        from atum_private.hermes_usage_keys k2
        join atum_private.guest_key_months m2
          on m2.key_hash = k2.key_hash
         and m2.month = month_start
       where k2.payer = p_owner
         and k2.agent = p_agent
         and k2.audience_type = 'guest'
         and k2.audience_scope_id = p_contact
         and k2.key_hash <> p_key
    ) then
      return null;
    end if;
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
  select m.baseline into baseline
    from atum_private.guest_key_months m
   where m.key_hash = p_key and m.month = month_start;
  if baseline is null then
    return null;
  end if;
  return baseline + c.monthly_micro_usd;
end $$;

-- 3.2 Replace atum.guest_contact_bind_intro (§6.4 Rev 3, closes R2 #6).
-- When the existing enabled row is source = 'contacts', applies the owner's requested cap,
-- bumps revision and cap-outbox, keeps the contact's winning room, and lets the source guard
-- convert the row to 'owner' and carry the old contribution atomically at bind time.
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

  perform pg_advisory_xact_lock(
    hashtextextended('atum.agent-public-access:' || p_agent::text, 0)
  );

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
    if c.source = 'contacts' then
      -- Convert reach row -> owner at the owner's requested cap while keeping the winning room.
      update atum_private.guest_contacts
         set monthly_micro_usd = p_monthly_micro_usd,
             revision = revision + 1
       where id = c.id
      returning * into c;
      update atum_private.hermes_cap_outbox
         set revision = revision + 1
       where audience_type = 'guest' and audience_scope_id = c.id;
      return to_jsonb(c);
    elsif c.room = p_room and c.monthly_micro_usd = p_monthly_micro_usd then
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

-- 3.3 Replace atum.agent_public_access_read (§6.1, §6.3, §6.7).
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

  if not found or v_row.agent is null then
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
      'contactsReach', false,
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

-- 3.4 Replace atum.agent_public_access_write (§6.1, §6.3, §6.5, §6.7).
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
  v_effective_reach boolean;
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
  -- Serializes with retirement (which locks assistants FOR UPDATE first) and eliminates row-lock inversion.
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

  v_prev_mode := coalesce(v_existing.audience_mode, 'only_me');
  v_prev_reach := coalesce(v_existing.contacts_reach, false);
  v_prev_effective_reach := v_prev_reach and v_prev_mode <> 'only_me';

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

  -- Reach fields (§6.1, §6.7).
  if p_input ? 'contactsReach' then
    if jsonb_typeof(p_input->'contactsReach') <> 'boolean' then
      raise exception 'matrix_invalid' using errcode = '22023';
    end if;
    v_contacts_reach := (p_input->>'contactsReach')::boolean;
    if v_mode = 'only_me' and v_contacts_reach then
      raise exception 'matrix_invalid' using errcode = '22023';
    end if;
  else
    -- §6.7: When audience_mode moves from only_me and contactsReach is not supplied, reach is written false.
    if v_prev_mode = 'only_me' and v_mode <> 'only_me' then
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

  -- Lifecycle & readiness gates (§6.5, §6.7).
  if v_effective_reach then
    if v_assistant_status <> 'active' or v_rt_state <> 'active' or v_rt_desired <> 'running' then
      raise exception 'assistant_not_ready' using errcode = 'PT409';
    end if;
  else
    if v_assistant_status <> 'active' or (v_mode <> 'only_me' and v_rt_state <> 'active') then
      raise exception 'matrix_denied';
    end if;
  end if;

  -- Admission stop & funding gates when enabling effective reach or raising reach caps (§6.7, §7.2; OD-2 = Yes).
  if v_effective_reach and (
    not v_prev_effective_reach
    or v_contacts_budget > coalesce(v_existing.contacts_monthly_budget_micro_usd, 0)
    or v_contact_cap > coalesce(v_existing.contact_monthly_micro_usd, 0)
  ) then
    if exists (
      select 1 from atum_private.audience_admission_stops
       where scope = 'contacts'
    ) then
      raise exception 'contacts_reach_paused' using errcode = 'PT503';
    end if;
  end if;

  if v_effective_reach and (
    not v_prev_effective_reach
    or v_contacts_budget > coalesce(v_existing.contacts_monthly_budget_micro_usd, 0)
  ) then
    if exists (
      select 1 from atum_private.hermes_payer_stops where payer = p_owner
    ) or coalesce((ledger._balances(p_owner)->>'available')::bigint, 0) <= 0 then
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

-- 3.5 Replace atum.agent_stranger_approve (§6.5: acquires owner-visitor lock, then policy lock if promoting).
create or replace function atum.agent_stranger_approve(
  p_owner uuid,
  p_agent uuid,
  p_session uuid,
  p_promote_to_guest boolean default false,
  p_monthly_micro_usd bigint default null
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_visitor_principal uuid;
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

  -- Advisory order (§6.5): session -> owner-visitor -> policy.
  perform pg_advisory_xact_lock(
    hashtextextended('atum.stranger-session:' || p_session::text, 0)
  );

  select s.visitor_principal into v_visitor_principal
    from atum_private.stranger_sessions s
   where s.id = p_session and s.owner = p_owner and s.agent = p_agent;
  if not found then
    raise exception 'matrix_not_found';
  end if;

  perform pg_advisory_xact_lock(
    hashtextextended('atum.owner-visitor:' || p_owner::text || ':' || v_visitor_principal::text, 0)
  );

  if v_promote then
    perform pg_advisory_xact_lock(
      hashtextextended('atum.agent-public-access:' || p_agent::text, 0)
    );
  end if;

  select * into v_session
    from atum_private.stranger_sessions
   where id = p_session and owner = p_owner and agent = p_agent
     for update;
  if not found then
    raise exception 'matrix_not_found';
  end if;

  -- Re-read block table after acquiring owner-visitor lock (§6.5).
  if v_session.state = 'blocked' or exists (
    select 1 from atum_private.agent_stranger_blocks b
     where b.owner = p_owner
       and (b.agent is null or b.agent = p_agent)
       and (b.visitor_principal = v_session.visitor_principal or b.visitor_mxid = v_session.visitor_mxid)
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

-- 3.6 Replace atum.agent_stranger_block (§6.5: acquires owner-visitor lock and policy lock(s) in order).
create or replace function atum.agent_stranger_block(
  p_owner uuid,
  p_agent uuid,
  p_session uuid,
  p_block_all_assistants boolean default false
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_visitor_principal uuid;
  v_visitor_mxid text;
  v_session atum_private.stranger_sessions;
  v_block_all boolean := coalesce(p_block_all_assistants, false);
  v_agent_mas_user text;
  v_agent_mxid text;
  v_disabled_contacts uuid[];
  v_lock_agent uuid;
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

  -- Advisory order (§6.5): session -> owner-visitor -> policy (ascending agent id).
  perform pg_advisory_xact_lock(
    hashtextextended('atum.stranger-session:' || p_session::text, 0)
  );

  select s.visitor_principal, s.visitor_mxid into v_visitor_principal, v_visitor_mxid
    from atum_private.stranger_sessions s
   where s.id = p_session and s.owner = p_owner and s.agent = p_agent;
  if not found then
    raise exception 'matrix_not_found';
  end if;

  perform pg_advisory_xact_lock(
    hashtextextended('atum.owner-visitor:' || p_owner::text || ':' || v_visitor_principal::text, 0)
  );

  for v_lock_agent in
    select distinct ag
      from (
        select p_agent as ag
        union
        select gc.agent as ag
          from atum_private.guest_contacts gc
         where v_block_all
           and gc.owner = p_owner
           and gc.mxid = v_visitor_mxid
      ) t
     order by ag
  loop
    perform pg_advisory_xact_lock(
      hashtextextended('atum.agent-public-access:' || v_lock_agent::text, 0)
    );
  end loop;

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

-- 3.7 New atum.agent_contact_block (§6.5: block a contact without requiring any stranger session).
create function atum.agent_contact_block(
  p_owner uuid,
  p_agent uuid,
  p_visitor_mxid text,
  p_block_all boolean default false
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_block_all boolean := coalesce(p_block_all, false);
  v_visitor_principal uuid;
  v_lock_agent uuid;
  v_disabled_contacts uuid[];
  v_rooms jsonb;
begin
  if p_owner is null or p_agent is null
     or p_visitor_mxid is null
     or p_visitor_mxid !~ '^@[^[:space:],]{1,255}:[^[:space:],]{1,255}$'
     or p_visitor_mxid ~* '^@(agent|app)-' then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  if not exists (
    select 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active'
  ) or not exists (
    select 1 from atum_private.agent_runtime
     where owner = p_owner and agent = p_agent and runtime = 'hermes'
  ) then
    raise exception 'matrix_denied';
  end if;

  -- Resolve visitor principal through the active/existing human + MAS identity join.
  select h.principal into v_visitor_principal
    from atum_private.human_matrix_users h
    join atum.principals p on p.id = h.principal
    join atum.principal_identities pi
      on pi.principal = h.principal and pi.issuer = h.issuer and pi.subject = h.mas_user
   where h.issuer = 'https://auth.atumplatform.com/'
     and h.matrix_user = p_visitor_mxid
     and p.kind = 'human'
   limit 1;

  if v_visitor_principal is null then
    raise exception 'matrix_not_found';
  end if;
  if v_visitor_principal = p_owner then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  -- Advisory order (§6.5): owner-visitor -> policy (ascending agent id).
  perform pg_advisory_xact_lock(
    hashtextextended('atum.owner-visitor:' || p_owner::text || ':' || v_visitor_principal::text, 0)
  );

  for v_lock_agent in
    select distinct ag
      from (
        select p_agent as ag
        union
        select gc.agent as ag
          from atum_private.guest_contacts gc
         where v_block_all
           and gc.owner = p_owner
           and gc.mxid = p_visitor_mxid
      ) t
     order by ag
  loop
    perform pg_advisory_xact_lock(
      hashtextextended('atum.agent-public-access:' || v_lock_agent::text, 0)
    );
  end loop;

  insert into atum_private.agent_stranger_blocks (owner, agent, visitor_principal, visitor_mxid)
  values (
    p_owner,
    case when v_block_all then null else p_agent end,
    v_visitor_principal,
    p_visitor_mxid
  )
  on conflict (owner, coalesce(agent, '00000000-0000-0000-0000-000000000000'::uuid), visitor_principal)
  do nothing;

  -- Disable every enabled guest row in scope (not marked as reach: converts to 'owner' & carries cap).
  with disabled as (
    update atum_private.guest_contacts
       set enabled = false,
           revision = revision + 1
     where owner = p_owner
       and mxid = p_visitor_mxid
       and (v_block_all or agent = p_agent)
       and enabled
    returning id
  )
  select array_agg(id) into v_disabled_contacts from disabled;

  if v_disabled_contacts is not null and cardinality(v_disabled_contacts) > 0 then
    update atum_private.hermes_cap_outbox
       set revision = revision + 1
     where audience_type = 'guest'
       and audience_scope_id = any(v_disabled_contacts);
  end if;

  -- Block every stranger session in scope.
  update atum_private.stranger_sessions
     set state = 'blocked',
         revision = revision + 1,
         revoked_at = coalesce(revoked_at, clock_timestamp())
   where owner = p_owner
     and visitor_principal = v_visitor_principal
     and (v_block_all or agent = p_agent)
     and state <> 'blocked';

  -- Return every affected room (from both guest_contacts and stranger_sessions in scope)
  -- so Shell can leave each room best-effort.
  select coalesce(
    jsonb_agg(
      jsonb_build_object(
        'agent', r.agent,
        'agentMasUser', m.mas_user,
        'agentMxid', m.matrix_user,
        'room', r.room
      )
      order by r.agent, r.room
    ),
    '[]'::jsonb
  ) into v_rooms
  from (
    select gc.agent, gc.room
      from atum_private.guest_contacts gc
     where gc.owner = p_owner
       and gc.mxid = p_visitor_mxid
       and (v_block_all or gc.agent = p_agent)
    union
    select ss.agent, ss.room
      from atum_private.stranger_sessions ss
     where ss.owner = p_owner
       and ss.visitor_principal = v_visitor_principal
       and (v_block_all or ss.agent = p_agent)
  ) r
  join atum.matrix_agents m
    on m.owner = p_owner
   and m.principal = r.agent
   and m.app_id is null;

  return jsonb_build_object(
    'blocked', true,
    'visitorMxid', p_visitor_mxid,
    'blockAllAssistants', v_block_all,
    'rooms', v_rooms
  );
end $$;

-- 3.8 New 5-arg & replaced 4-arg atum.public_agent_start_context (§6.2, §6.7).
-- Keeps 4-arg signature intact for 0610 compatibility; 5-arg overload adds p_owner_mxid selector.
create function atum.public_agent_start_context(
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
    if v_guest.source = 'contacts' and exists (
      select 1 from atum_private.audience_admission_stops where scope = 'contacts'
    ) then
      raise exception 'contacts_reach_paused' using errcode = 'PT503';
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
      'desiredState', case when v_guest.source = 'contacts' and not v_key_ready then 'preparing' else 'active' end,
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

  -- 2. Contact reach branch (§6.2, §6.7; OD-7 = No: origin = 'manual' required).
  -- Placed AFTER existing-friend return and BEFORE both friends_only and existing-session return.
  if v_access.contacts_reach
     and not exists (
       select 1 from atum_private.audience_admission_stops where scope = 'contacts'
     )
     and exists (
       select 1
         from atum_private.personal_contacts pc
        where pc.owner = v_target_owner
          and pc.subject = p_caller
          and pc.origin = 'manual'
     ) then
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
      'audienceMode', v_access.audience_mode,
      'desiredState', 'preparing',
      'existingRoom', v_existing.room,
      'existingSessionId', v_existing.id,
      'publicGreeting', null
    );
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

create or replace function atum.public_agent_start_context(
  p_caller uuid,
  p_handle text default null,
  p_agent_mxid text default null,
  p_intro_note text default null
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  return atum.public_agent_start_context(p_caller, p_handle, p_agent_mxid, p_intro_note, null);
end $$;

-- 3.9 Replace atum.public_agent_start_bind (§6.4 Rev 3 R2 #7, §6.5 owner-visitor lock, §9.4 R1 P2 visitor quota lock).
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
  v_guest atum_private.guest_contacts;
  v_session atum_private.stranger_sessions;
  v_monthly_visitors integer;
  v_desired_state text;
  v_intro text := nullif(btrim(coalesce(p_intro_note, '')), '');
  v_created boolean := false;
  v_key_ready boolean := false;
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

  -- Advisory order (§6.5): start -> owner-visitor -> policy.
  perform pg_advisory_xact_lock(
    hashtextextended('atum.stranger-start:' || p_agent::text || ':' || p_caller::text, 0)
  );

  select m.owner, m.issuer, coalesce(nullif(btrim(s.display_name), ''), 'Atum')
    into v_owner, v_issuer, v_assistant_name
    from atum.matrix_agents m
    join atum.principals ap on ap.id = m.principal and ap.kind = 'agent' and ap.state = 'active'
    join atum.principals op on op.id = m.owner and op.kind = 'human' and op.state = 'active'
    join atum.assistants s on s.principal = m.principal and s.owner_principal = m.owner and s.status = 'active'
    join atum_private.agent_runtime rt on rt.owner = m.owner and rt.agent = m.principal and rt.runtime = 'hermes' and rt.state = 'active' and rt.desired = 'running'
   where m.principal = p_agent and m.app_id is null and m.issuer = 'https://auth.atumplatform.com/'
   limit 1;
  if v_owner is null then
    raise exception 'public_agent_unavailable' using errcode = '42501';
  end if;
  if v_owner = p_caller then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  perform pg_advisory_xact_lock(
    hashtextextended('atum.owner-visitor:' || v_owner::text || ':' || p_caller::text, 0)
  );

  -- Re-read block table after acquiring owner-visitor lock (§6.5).
  if exists (
    select 1 from atum_private.agent_stranger_blocks b
     where b.owner = v_owner
       and (b.agent is null or b.agent = p_agent)
       and (b.visitor_principal = p_caller or b.visitor_mxid = v_caller_mxid)
  ) then
    raise exception 'public_agent_unavailable' using errcode = '42501';
  end if;

  -- Serialize with policy/reach and serialize stranger_max_monthly_visitors across callers (§9.4 R1 P2).
  perform pg_advisory_xact_lock(
    hashtextextended('atum.agent-public-access:' || p_agent::text, 0)
  );

  select h.matrix_user into v_owner_mxid
    from atum_private.human_matrix_users h
   where h.principal = v_owner and h.issuer = v_issuer
   limit 1;
  v_owner_name := atum_private.guest_owner_display_name(v_owner, v_owner_mxid);

  -- §6.4 Rev 3 (closes R2 #7 / R-28): re-read enabled guest row under shared lock.
  -- If an enabled guest row (reach or owner) already exists, create NO stranger session
  -- and return the canonical friend result.
  select * into v_guest
    from atum_private.guest_contacts gc
   where gc.owner = v_owner
     and gc.agent = p_agent
     and gc.mxid = v_caller_mxid
     and gc.enabled = true
     for share;
  if found then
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
      'bindAs', 'friend',
      'room', v_guest.room,
      'state', case when v_guest.source = 'contacts' and not v_key_ready then 'preparing' else 'active' end,
      'sessionId', null,
      'created', false,
      'attribution', jsonb_build_object(
        'ownerMxid', v_owner_mxid,
        'ownerDisplayName', v_owner_name,
        'assistantDisplayName', v_assistant_name,
        'kind', 'assistant'
      )
    );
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

-- 3.10 New atum.contact_reach_bind (§6.2, §6.3, §6.4, §6.5).
-- Exact §6.5 lock order: owner-visitor -> both principals (share nowait, id order) ->
-- assistant & runtime (share) -> policy advisory + policy row (update) ->
-- owner's contact book (share) + manual contact -> guest row (update) -> stranger session (update).
create function atum.contact_reach_bind(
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
  select * into v_access
    from atum_private.agent_public_access
   where agent = p_agent and owner = v_owner
     for update;
  if not found or v_access.audience_mode = 'only_me' then
    raise exception 'public_agent_unavailable' using errcode = '42501';
  end if;
  if not v_access.contacts_reach then
    raise exception 'friends_only' using errcode = '42501';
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
    when v_access.contacts_carry_month = v_month then coalesce(v_access.contacts_carry_micro_usd, 0)
    else 0::bigint
  end;
  v_allocated := v_row_alloc + v_carry;

  v_old_contrib := case
    when v_guest.id is not null and v_guest.reach_closed_month = v_month
      then v_guest.monthly_micro_usd
    else 0::bigint
  end;
  v_new_cap := v_access.contact_monthly_micro_usd;
  v_delta := greatest(0::bigint, v_new_cap - v_old_contrib);

  if v_allocated + v_delta > v_access.contacts_monthly_budget_micro_usd then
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

-- 3.11 New atum.contact_reach_unbind (§6.3 rule 9, §6.4, §6.5, R-26).
-- Closes a newly bound reach row after a confirmed invite_denied and releases its unused
-- monthly allocation ONLY when zero guest_events exist for that contact row.
create function atum.contact_reach_unbind(
  p_caller uuid,
  p_agent uuid,
  p_room text
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_owner uuid;
  v_caller_mxid text;
  v_guest atum_private.guest_contacts;
  v_month date := date_trunc('month', clock_timestamp() at time zone 'UTC')::date;
  v_has_events boolean;
begin
  if p_caller is null or p_agent is null
     or p_room is null or p_room !~ '^![^[:space:],]{1,255}:[^[:space:],]{1,255}$' then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  select m.owner into v_owner
    from atum.matrix_agents m
   where m.principal = p_agent
     and m.app_id is null
     and m.issuer = 'https://auth.atumplatform.com/'
   limit 1;
  if v_owner is null then
    return jsonb_build_object('unbound', false, 'released', false);
  end if;

  -- Advisory order (§6.5): owner-visitor -> policy.
  perform pg_advisory_xact_lock(
    hashtextextended('atum.owner-visitor:' || v_owner::text || ':' || p_caller::text, 0)
  );
  perform pg_advisory_xact_lock(
    hashtextextended('atum.agent-public-access:' || p_agent::text, 0)
  );

  select h.matrix_user into v_caller_mxid
    from atum_private.human_matrix_users h
   where h.principal = p_caller
     and h.issuer = 'https://auth.atumplatform.com/'
   limit 1;
  if v_caller_mxid is null then
    return jsonb_build_object('unbound', false, 'released', false);
  end if;

  select * into v_guest
    from atum_private.guest_contacts gc
   where gc.owner = v_owner
     and gc.agent = p_agent
     and gc.mxid = v_caller_mxid
     and gc.room = p_room
     and gc.source = 'contacts'
     and gc.enabled = true
     for update;
  if not found then
    return jsonb_build_object('unbound', false, 'released', false);
  end if;

  select exists (
    select 1 from atum_private.guest_events e where e.contact = v_guest.id
  ) into v_has_events;

  if not v_has_events then
    perform set_config('atum.guest_writer', 'reach_unbind', true);
    update atum_private.guest_contacts
       set enabled = false,
           reach_closed_month = null,
           revision = revision + 1
     where id = v_guest.id;
    perform set_config('atum.guest_writer', '', true);
  else
    perform set_config('atum.guest_writer', 'reach', true);
    update atum_private.guest_contacts
       set enabled = false,
           reach_closed_month = v_month,
           revision = revision + 1
     where id = v_guest.id;
    perform set_config('atum.guest_writer', '', true);
  end if;

  update atum_private.hermes_cap_outbox
     set revision = revision + 1
   where audience_type = 'guest' and audience_scope_id = v_guest.id;

  return jsonb_build_object(
    'unbound', true,
    'released', not v_has_events,
    'room', p_room
  );
end $$;

-- 3.12 Replace atum.invite_guard_agent_policies() (§6.7, §7.2).
-- Emits 'anyone' for effective reach unless 'contacts' admission stop is set.
create or replace function atum.invite_guard_agent_policies() returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select coalesce(
    jsonb_object_agg(
      a.matrix_user,
      case
        when apa.audience_mode in ('anyone_requests', 'anyone_front_desk')
          and not exists (
            select 1 from atum_private.audience_admission_stops st
             where st.scope = 'stranger'
          ) then 'anyone'
        when apa.contacts_reach
          and apa.audience_mode <> 'only_me'
          and not exists (
            select 1 from atum_private.audience_admission_stops st
             where st.scope = 'contacts'
          ) then 'anyone'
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
    and (
      not exists (
        select 1 from atum_private.audience_admission_stops st
         where st.scope = 'stranger'
      )
      or (
        apa.contacts_reach
        and not exists (
          select 1 from atum_private.audience_admission_stops st
           where st.scope = 'contacts'
        )
      )
    )
$$;

-- S10 dual-erasure deadlock prevention (§10.3, §11 R-38 ⇄):
-- Acquires cross-principal locks in strict global order before 0573/0635/0610 touch
-- personal_contact_books, agent_public_access, and guest_contacts, preserving the
-- contiguous 0617 -> 0573 -> 0635 -> 0636 -> 0641 -> 0642 S10 marker chain untouched.
create or replace function atum_private.contacts_reach_s10_prelock(p_principal uuid) returns void
language plpgsql set search_path = pg_catalog, pg_temp as $$
declare
  v_mxids text[];
  v_owners uuid[];
begin
  if p_principal is null then
    return;
  end if;

  perform set_config('atum.s10_erasing', 'on', true);

  select coalesce(array_agg(distinct m), '{}'::text[]) into v_mxids
    from (
      select h.matrix_user as m
        from atum_private.human_matrix_users h
       where h.principal = p_principal
      union
      select ss.visitor_mxid as m
        from atum_private.stranger_sessions ss
       where ss.visitor_principal = p_principal
    ) mx
   where m is not null;

  select coalesce(array_agg(distinct o order by o), '{}'::uuid[]) into v_owners
    from (
      select p_principal as o
      union
      select c.owner as o
        from atum_private.personal_contacts c
       where c.subject = p_principal
      union
      select gc.owner as o
        from atum_private.guest_contacts gc
       where cardinality(v_mxids) > 0
         and gc.mxid = any(v_mxids)
    ) owners;

  perform 1
    from atum_private.personal_contact_books
   where owner = any(v_owners)
   order by owner
   for update;

  perform 1
    from atum_private.agent_public_access
   where owner = any(v_owners)
   order by agent
   for update;

  perform 1
    from atum_private.guest_contacts
   where owner = p_principal
      or (cardinality(v_mxids) > 0 and mxid = any(v_mxids))
   order by id
   for update;
end $$;

do $s10_prelock$
declare
  body text;
  marker text := 'perform atum_private.account_deletion_assert_storage_empty(p,s.legacy_user);';
  injection text := 'perform atum_private.contacts_reach_s10_prelock(p);';
begin
  body := pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure);
  if position(injection in body) = 0 then
    if length(body) - length(replace(body, marker, '')) <> length(marker) then
      raise exception '0643 account deletion erasure predecessor drift';
    end if;
    execute replace(body, marker, marker || E'\n ' || injection);
  end if;
end $s10_prelock$;

-- ── 4. Least-privilege ACLs (zero client/service table grant changes) ────────

revoke all on function
  atum_private.agent_contacts_add_carry(uuid, uuid, date, bigint),
  atum_private.guest_contacts_source_guard(),
  atum_private.contacts_close_reach_on_remove(),
  atum_private.contacts_reach_s10_prelock(uuid)
from public, anon, authenticated, service_role, atum_ratelimit_preparer, ledger_service, atum_drive_ingress;

revoke all on function
  atum.guest_usage_ceiling(uuid, uuid, uuid, text),
  atum.guest_contact_bind_intro(uuid, uuid, text, text, bigint),
  atum.agent_public_access_read(uuid, uuid),
  atum.agent_public_access_write(uuid, uuid, bigint, jsonb),
  atum.agent_stranger_approve(uuid, uuid, uuid, boolean, bigint),
  atum.agent_stranger_block(uuid, uuid, uuid, boolean),
  atum.agent_contact_block(uuid, uuid, text, boolean),
  atum.public_agent_start_context(uuid, text, text, text),
  atum.public_agent_start_context(uuid, text, text, text, text),
  atum.public_agent_start_bind(uuid, uuid, text, text),
  atum.contact_reach_bind(uuid, uuid, text),
  atum.contact_reach_unbind(uuid, uuid, text)
from public, anon, authenticated, service_role, atum_ratelimit_preparer, ledger_service, atum_drive_ingress;

grant execute on function
  atum.guest_usage_ceiling(uuid, uuid, uuid, text),
  atum.guest_contact_bind_intro(uuid, uuid, text, text, bigint),
  atum.agent_public_access_read(uuid, uuid),
  atum.agent_public_access_write(uuid, uuid, bigint, jsonb),
  atum.agent_stranger_approve(uuid, uuid, uuid, boolean, bigint),
  atum.agent_stranger_block(uuid, uuid, uuid, boolean),
  atum.agent_contact_block(uuid, uuid, text, boolean),
  atum.public_agent_start_context(uuid, text, text, text),
  atum.public_agent_start_context(uuid, text, text, text, text),
  atum.public_agent_start_bind(uuid, uuid, text, text),
  atum.contact_reach_bind(uuid, uuid, text),
  atum.contact_reach_unbind(uuid, uuid, text)
to service_role;

do $$ begin
  if exists (select 1 from pg_roles where rolname = 'atum_gateway_billing') then
    grant execute on function
      atum.guest_usage_ceiling(uuid, uuid, uuid, text)
    to atum_gateway_billing;
  end if;
end $$;

revoke all on function
  atum.invite_guard_agent_policies()
from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

grant execute on function
  atum.invite_guard_agent_policies()
to atum_ratelimit_preparer;

notify pgrst, 'reload schema';
commit;
