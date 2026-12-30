-- MSG-SLICE-4: friend's bot warm outbound intro, zero-enumeration assistant
-- attribution, dynamic owner display name projection, and billing-role guest
-- runtime table grants.
begin;
set local lock_timeout = '5s';

create function atum_private.guest_owner_display_name(p_owner uuid, p_owner_mxid text) returns text
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select coalesce(
    (select nullif(btrim(n.display_name), '') from atum_private.principal_handle_names n where n.principal = p_owner),
    (select nullif(btrim(al.handle), '') from atum_private.aliases al where al.principal = p_owner and al.state = 'assigned'),
    nullif(split_part(ltrim(coalesce(p_owner_mxid, ''), '@'), ':', 1), '')
  )
$$;
revoke all on function atum_private.guest_owner_display_name(uuid, text) from public, anon, authenticated, service_role;

alter function atum.agent_runtime_host_account(uuid, uuid, text, uuid, uuid, bigint) rename to guest_pre_0601_host_account;
revoke all on function atum.guest_pre_0601_host_account(uuid, uuid, text, uuid, uuid, bigint) from public, anon, authenticated, service_role;

create function atum.agent_runtime_host_account(p_computer uuid, p_incarnation uuid, p_digest text, p_owner uuid, p_agent uuid, p_generation bigint)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  result jsonb;
begin
  result := atum.guest_pre_0601_host_account(p_computer, p_incarnation, p_digest, p_owner, p_agent, p_generation);
  return result || jsonb_build_object(
    'ownerDisplayName',
    atum_private.guest_owner_display_name(p_owner, result->>'ownerUserId')
  );
end $$;

revoke all on function atum.agent_runtime_host_account(uuid, uuid, text, uuid, uuid, bigint) from public, anon, authenticated;
grant execute on function atum.agent_runtime_host_account(uuid, uuid, text, uuid, uuid, bigint) to service_role;
do $$ begin
  if exists(select 1 from pg_roles where rolname = 'atum_host_bridge') then
    execute 'revoke all on function atum.guest_pre_0601_host_account(uuid, uuid, text, uuid, uuid, bigint) from atum_host_bridge';
    execute 'grant execute on function atum.agent_runtime_host_account(uuid, uuid, text, uuid, uuid, bigint) to atum_host_bridge';
  end if;
end $$;

-- Server-written intro audit columns (never writable by anon/authenticated).
alter table atum_private.guest_contacts
  add column intro_event text check (intro_event is null or intro_event ~ '^\$[^[:space:]]{1,255}$'),
  add column intro_sent_at timestamptz,
  add constraint guest_contacts_intro_pair check ((intro_event is null) = (intro_sent_at is null));

create function atum.guest_contact_record_intro(p_owner uuid, p_agent uuid, p_contact uuid, p_event text)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  c atum_private.guest_contacts;
begin
  if p_owner is null or p_agent is null or p_contact is null
     or p_event is null or p_event !~ '^\$[^[:space:]]{1,255}$' then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;
  perform 1 from atum_private.agent_runtime
   where owner = p_owner and agent = p_agent and runtime = 'hermes' and state = 'active'
     for share;
  if not found then
    raise exception 'matrix_denied';
  end if;
  update atum_private.guest_contacts
     set intro_event = p_event,
         intro_sent_at = case
           when intro_event = p_event and intro_sent_at is not null then intro_sent_at
           else clock_timestamp()
         end
   where id = p_contact
     and owner = p_owner
     and agent = p_agent
  returning * into c;
  if c.id is null then
    raise exception 'matrix_denied';
  end if;
  return to_jsonb(c);
end $$;

-- Atomic single-winner room binding for warm outbound intros.
-- Exact retries leave revision and hermes_cap_outbox untouched; concurrent first-attempt
-- losers never overwrite the winning room or bump revision.
create function atum.guest_contact_bind_intro(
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

create function atum.guest_intro_context(p_owner uuid, p_agent uuid, p_mxid text)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  m atum.matrix_agents;
  v_owner_mxid text;
  v_existing_room text;
begin
  if p_owner is null or p_agent is null
     or p_mxid is null or p_mxid !~ '^@[^[:space:],]{1,255}:[^[:space:],]{1,255}$' then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active';
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum.principals where id = p_agent and kind = 'agent' and state = 'active';
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum_private.agent_runtime
   where owner = p_owner and agent = p_agent and runtime = 'hermes' and state = 'active'
     for share;
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum.assistants
   where owner_principal = p_owner and principal = p_agent and status = 'active';
  if not found then raise exception 'matrix_denied'; end if;
  select * into m from atum.matrix_agents
   where owner = p_owner and principal = p_agent and app_id is null;
  if not found then raise exception 'matrix_denied'; end if;

  select h.matrix_user into v_owner_mxid
    from atum_private.human_matrix_users h
   where h.principal = p_owner and h.issuer = m.issuer
   limit 1;

  select gc.room into v_existing_room
    from atum_private.guest_contacts gc
   where gc.owner = p_owner
     and gc.agent = p_agent
     and gc.mxid = p_mxid
     and gc.enabled = true
   limit 1;

  return jsonb_build_object(
    'issuer', m.issuer,
    'agentMasUser', m.mas_user,
    'agentMxid', m.matrix_user,
    'ownerMxid', v_owner_mxid,
    'ownerDisplayName', atum_private.guest_owner_display_name(p_owner, v_owner_mxid),
    'existingRoom', v_existing_room
  );
end $$;

-- Zero-enumeration assistant attribution: returns verified owner metadata ONLY
-- for assistants owned by p_caller OR where p_caller's recorded human MXID has
-- a matching guest_contacts row for that agent.
create function atum.matrix_agent_owner_attribution(p_caller uuid, p_mxids text[])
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
      )
  );
end $$;

-- Narrow SECURITY DEFINER row lock so atum_gateway_billing can acquire FOR SHARE
-- during GuestAuthority.reserve without holding UPDATE privilege on guest_contacts.
create function atum.guest_contact_lock_for_turn(p_owner uuid, p_agent uuid, p_sender text, p_room text)
returns table(id uuid, revision bigint)
language sql security definer set search_path = pg_catalog, pg_temp as $$
  select gc.id, gc.revision
    from atum_private.guest_contacts gc
   where gc.owner = p_owner
     and gc.agent = p_agent
     and gc.mxid = p_sender
     and gc.room = p_room
     and gc.enabled
     for share
$$;

revoke all on function
  atum.guest_contact_record_intro(uuid, uuid, uuid, text),
  atum.guest_contact_bind_intro(uuid, uuid, text, text, bigint),
  atum.guest_intro_context(uuid, uuid, text),
  atum.matrix_agent_owner_attribution(uuid, text[]),
  atum.guest_contact_lock_for_turn(uuid, uuid, text, text)
from public, anon, authenticated;

grant execute on function
  atum.guest_contact_record_intro(uuid, uuid, uuid, text),
  atum.guest_contact_bind_intro(uuid, uuid, text, text, bigint),
  atum.guest_intro_context(uuid, uuid, text),
  atum.matrix_agent_owner_attribution(uuid, text[]),
  atum.guest_contact_lock_for_turn(uuid, uuid, text, text)
to service_role;

-- Match deploy/gateway/billing-login.sql without rollout gap when billing role exists.
do $$ begin
  if exists(select 1 from pg_roles where rolname = 'atum_gateway_billing') then
    grant execute on function atum.guest_contact_lock_for_turn(uuid, uuid, text, text) to atum_gateway_billing;

    grant select, insert, update on table atum_private.guest_events to atum_gateway_billing;
    drop policy if exists atum_gateway_billing_select on atum_private.guest_events;
    create policy atum_gateway_billing_select on atum_private.guest_events for select to atum_gateway_billing using (true);
    drop policy if exists atum_gateway_billing_insert on atum_private.guest_events;
    create policy atum_gateway_billing_insert on atum_private.guest_events for insert to atum_gateway_billing with check (true);
    drop policy if exists atum_gateway_billing_update on atum_private.guest_events;
    create policy atum_gateway_billing_update on atum_private.guest_events for update to atum_gateway_billing using (true) with check (true);

    grant select, insert on table atum_private.guest_declines to atum_gateway_billing;
    drop policy if exists atum_gateway_billing_select on atum_private.guest_declines;
    create policy atum_gateway_billing_select on atum_private.guest_declines for select to atum_gateway_billing using (true);
    drop policy if exists atum_gateway_billing_insert on atum_private.guest_declines;
    create policy atum_gateway_billing_insert on atum_private.guest_declines for insert to atum_gateway_billing with check (true);

    grant select, insert on table atum_private.guest_key_months to atum_gateway_billing;
    drop policy if exists atum_gateway_billing_select on atum_private.guest_key_months;
    create policy atum_gateway_billing_select on atum_private.guest_key_months for select to atum_gateway_billing using (true);
    drop policy if exists atum_gateway_billing_insert on atum_private.guest_key_months;
    create policy atum_gateway_billing_insert on atum_private.guest_key_months for insert to atum_gateway_billing with check (true);
  end if;
end $$;

notify pgrst, 'reload schema';
commit;
