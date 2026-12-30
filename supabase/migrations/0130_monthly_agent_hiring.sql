-- Monthly hiring is a catalog purchase with a paid period, not a second wallet.
-- All money mutations take the existing account wallet lock first. The owner
-- consented to automatic Proton renewal; each customer must also consent.
alter table atum_private.catalog_offers add column billing_interval text
  generated always as (case when kind='agent' then 'month' else 'one_time' end) stored;

create table atum_private.agent_hires (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id),
  assistant_id uuid not null unique references atum.assistants(id),
  kind text not null default 'agent' check(kind='agent'),
  item_id text not null,
  offer_id uuid not null,
  consent_offer_version integer not null,
  consent_price_protons bigint not null check(consent_price_protons >= 0),
  consented_at timestamptz not null default now(),
  renewal_enabled boolean not null default true,
  cancelled_at timestamptz,
  billing_anchor timestamptz not null,
  period_number integer not null check(period_number > 0),
  period_start timestamptz not null,
  period_end timestamptz not null,
  current_purchase_id uuid references atum_private.catalog_purchases(id),
  next_attempt_at timestamptz not null,
  renewal_error text check(renewal_error in ('insufficient_protons','spending_disabled',
    'offer_changed','offer_unavailable','renewal_expired','denied','refunded','renewal_unavailable')),
  created_at timestamptz not null default now(),
  check(period_end > period_start),
  foreign key(kind,item_id) references atum_private.catalog_items(kind,id),
  foreign key(offer_id,consent_offer_version) references atum_private.catalog_offer_versions(offer_id,version)
);
create index agent_hires_due on atum_private.agent_hires(next_attempt_at) where renewal_enabled;

create table atum_private.agent_hire_periods (
  hire_id uuid not null references atum_private.agent_hires(id),
  purchase_id uuid not null unique references atum_private.catalog_purchases(id),
  period_start timestamptz not null,
  period_end timestamptz not null check(period_end > period_start),
  created_at timestamptz not null default now(),
  primary key(hire_id,period_start)
);
create trigger agent_hire_periods_immutable before update or delete
  on atum_private.agent_hire_periods for each row execute function atum.guard_action_append_only();
alter table atum_private.agent_hires enable row level security;
alter table atum_private.agent_hire_periods enable row level security;
revoke all on atum_private.agent_hires,atum_private.agent_hire_periods from public,anon,authenticated,service_role;

-- Calendar months retain the original day/time (Jan 31 -> Feb 28 -> Mar 31),
-- independently of the database session timezone and daylight saving changes.
create function atum_private.hire_month_boundary(anchor timestamptz, months integer)
returns timestamptz language sql immutable set search_path='' as $$
  select (anchor at time zone 'UTC' + pg_catalog.make_interval(months=>months)) at time zone 'UTC';
$$;

create function atum_private.agent_hire_active(hire atum_private.agent_hires)
returns boolean language sql stable set search_path='' as $$
  select hire.period_start <= now() and hire.period_end > now()
    and exists(select 1 from atum_private.catalog_purchases p
      where p.id=hire.current_purchase_id and p.status='completed');
$$;

create function atum_private.agent_hire_projection(hire atum_private.agent_hires)
returns jsonb language sql stable set search_path='' as $$
  select jsonb_build_object('id',hire.id,'assistant_id',hire.assistant_id,
    'item_id',hire.item_id,'offer_id',hire.offer_id,'offer_version',hire.consent_offer_version,
    'price_protons',hire.consent_price_protons,'billing_interval','month',
    'renewal_enabled',hire.renewal_enabled,'period_start',hire.period_start,'period_end',hire.period_end,
    'state',case when atum_private.agent_hire_active(hire) then 'active' else 'paused' end,
    'renewal_error',hire.renewal_error,'cancelled_at',hire.cancelled_at);
$$;

-- A single paid-period writer reuses catalog receipts/debits/refunds. Callers
-- hold the account wallet and hire locks and have checked authority/consent.
create function atum_private.charge_agent_hire_period(target_hire_id uuid, request_id uuid)
returns jsonb language plpgsql set search_path='' as $$
declare hire atum_private.agent_hires%rowtype; purchase atum_private.catalog_purchases%rowtype;
begin
  select * into strict hire from atum_private.agent_hires where id=target_hire_id;
  if hire.consent_price_protons > 0 and not coalesce((select spending_enabled
    from atum_private.proton_commercial_settings where singleton),false) then
    raise exception 'spending_disabled' using errcode='55000';
  end if;
  if (select balance_protons from atum_private.proton_wallets where user_id=hire.user_id)
    - atum_private.proton_held(hire.user_id) < hire.consent_price_protons then
    raise exception 'insufficient_protons' using errcode='P0001';
  end if;
  insert into atum_private.catalog_purchases(user_id,idempotency_key,offer_id,offer_version,kind,
    item_id,assistant_id,amount_protons)
    values(hire.user_id,request_id,hire.offer_id,hire.consent_offer_version,'agent',
      hire.item_id,hire.assistant_id,hire.consent_price_protons) returning * into purchase;
  if hire.consent_price_protons > 0 then
    insert into atum_private.proton_catalog_debits(purchase_id,user_id,amount_protons)
      values(purchase.id,hire.user_id,hire.consent_price_protons);
    update atum_private.proton_wallets set balance_protons=balance_protons-hire.consent_price_protons
      where user_id=hire.user_id;
  end if;
  insert into atum_private.agent_hire_periods(hire_id,purchase_id,period_start,period_end)
    values(hire.id,purchase.id,hire.period_start,hire.period_end);
  update atum_private.agent_hires set current_purchase_id=purchase.id,renewal_error=null,
    next_attempt_at=period_end where id=hire.id returning * into hire;
  -- Monthly rights live in paid periods. Do not project them as perpetual
  -- training grants in the signed catalog entitlement proof.
  return jsonb_build_object('outcome','completed',
    'purchase',atum_private.catalog_purchase_projection(purchase),
    'subscription',atum_private.agent_hire_projection(hire));
end;
$$;

create function atum.desktop_hire_agent(target_user_id uuid,target_assistant_id uuid,
  target_offer_id uuid,target_offer_version integer,target_idempotency_key uuid,
  accept_automatic_renewal boolean)
returns jsonb language plpgsql security definer set search_path='' as $$
declare prior atum_private.catalog_purchase_requests%rowtype; offer atum_private.catalog_offers%rowtype;
  hire atum_private.agent_hires%rowtype; result jsonb; start_at timestamptz := now();
begin
  if not atum.public_managed_subject_eligible(target_user_id) then
    raise exception 'denied' using errcode='42501'; end if;
  if accept_automatic_renewal is distinct from true or target_assistant_id is null
    or target_offer_id is null or target_offer_version is null or target_offer_version < 1
    or target_idempotency_key is null then raise exception 'invalid_request' using errcode='22023'; end if;
  perform atum_private.ensure_proton_wallet(target_user_id);
  perform 1 from atum_private.proton_wallets where user_id=target_user_id for update;
  select * into prior from atum_private.catalog_purchase_requests
    where user_id=target_user_id and idempotency_key=target_idempotency_key;
  if found then
    if prior.offer_id<>target_offer_id or prior.offer_version<>target_offer_version
      or prior.assistant_id is distinct from target_assistant_id
      or not (prior.result ? 'subscription') then raise exception 'idempotency_conflict' using errcode='22023'; end if;
    select * into hire from atum_private.agent_hires where assistant_id=target_assistant_id and user_id=target_user_id;
    -- A replay never renews consent, rehires a cancelled employee, or charges again.
    return case when hire.id is null then prior.result else
      prior.result || jsonb_build_object('subscription',atum_private.agent_hire_projection(hire)) end;
  end if;
  perform 1 from atum.assistants where id=target_assistant_id and owner_user_id=target_user_id
    and status='active' and identity_id is not null and not is_default for share;
  if not found then raise exception 'denied' using errcode='42501'; end if;
  select * into offer from atum_private.catalog_offers where id=target_offer_id for share;
  if offer.id is null or offer.kind<>'agent' or not offer.active or not exists(
    select 1 from atum_private.catalog_items where kind='agent' and id=offer.item_id and state='listed'
      and source='{"type":"cloud_agent"}'::jsonb) then
    raise exception 'offer_unavailable' using errcode='22023'; end if;
  if offer.version<>target_offer_version then
    result := jsonb_build_object('outcome','offer_changed','subscription',null,'offer',jsonb_build_object('id',offer.id,
      'version',offer.version,'price_protons',offer.price_protons,'billing_interval','month'));
    insert into atum_private.catalog_purchase_requests(user_id,idempotency_key,offer_id,offer_version,assistant_id,result)
      values(target_user_id,target_idempotency_key,target_offer_id,target_offer_version,target_assistant_id,result);
    return result;
  end if;
  select * into hire from atum_private.agent_hires where assistant_id=target_assistant_id for update;
  if found and (hire.user_id<>target_user_id or hire.item_id<>offer.item_id or hire.offer_id<>offer.id) then
    raise exception 'hire_conflict' using errcode='22023'; end if;
  if hire.id is not null and atum_private.agent_hire_active(hire) then
    update atum_private.agent_hires set consent_offer_version=offer.version,
      consent_price_protons=offer.price_protons,consented_at=now(),renewal_enabled=true,
      cancelled_at=null,renewal_error=null,next_attempt_at=period_end
      where id=hire.id returning * into hire;
    result := jsonb_build_object('outcome','already_active','subscription',atum_private.agent_hire_projection(hire));
  else
    insert into atum_private.agent_hires(user_id,assistant_id,item_id,offer_id,consent_offer_version,
      consent_price_protons,billing_anchor,period_number,period_start,period_end,next_attempt_at)
      values(target_user_id,target_assistant_id,offer.item_id,offer.id,offer.version,offer.price_protons,
        start_at,1,start_at,atum_private.hire_month_boundary(start_at,1),atum_private.hire_month_boundary(start_at,1))
      on conflict(assistant_id) do update set consent_offer_version=excluded.consent_offer_version,
        consent_price_protons=excluded.consent_price_protons,consented_at=now(),renewal_enabled=true,
        cancelled_at=null,billing_anchor=excluded.billing_anchor,period_number=1,
        period_start=excluded.period_start,period_end=excluded.period_end,next_attempt_at=excluded.next_attempt_at
      returning * into hire;
    result := atum_private.charge_agent_hire_period(hire.id,target_idempotency_key);
  end if;
  insert into atum_private.catalog_purchase_requests(user_id,idempotency_key,offer_id,offer_version,assistant_id,result)
    values(target_user_id,target_idempotency_key,target_offer_id,target_offer_version,target_assistant_id,result);
  return result;
end;
$$;

create function atum.desktop_cancel_agent_hire(target_user_id uuid,target_hire_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare hire atum_private.agent_hires%rowtype;
begin
  perform 1 from atum_private.proton_wallets where user_id=target_user_id for update;
  update atum_private.agent_hires set renewal_enabled=false,cancelled_at=coalesce(cancelled_at,now())
    where id=target_hire_id and user_id=target_user_id returning * into hire;
  if not found then raise exception 'not_found' using errcode='P0002'; end if;
  return atum_private.agent_hire_projection(hire);
end;
$$;

create function atum.desktop_agent_hires(target_user_id uuid)
returns jsonb language sql security definer set search_path='' as $$
  select coalesce(jsonb_agg(atum_private.agent_hire_projection(h) order by h.created_at),'[]'::jsonb)
    from atum_private.agent_hires h where h.user_id=target_user_id;
$$;

-- A failed renewal pauses use at the paid end. Retry for three days; after
-- that an explicit rehire starts a fresh month. Never back-bill missed months.
create function atum_private.renew_agent_hire(target_hire_id uuid)
returns text language plpgsql set search_path='' as $$
declare owner_id uuid; hire atum_private.agent_hires%rowtype; offer atum_private.catalog_offers%rowtype;
  failure text; attempt_time timestamptz := now();
begin
  select user_id into owner_id from atum_private.agent_hires where id=target_hire_id;
  perform 1 from atum_private.proton_wallets where user_id=owner_id for update;
  select * into hire from atum_private.agent_hires where id=target_hire_id for update;
  if not found or not hire.renewal_enabled or hire.next_attempt_at>attempt_time
    or hire.period_end>attempt_time then return 'not_due'; end if;
  if hire.period_end + interval '3 days' <= attempt_time then failure := 'renewal_expired';
  elsif not atum.public_managed_subject_eligible(owner_id) or not exists(
    select 1 from atum.assistants where id=hire.assistant_id and owner_user_id=owner_id and status='active') then failure := 'denied';
  elsif not exists(select 1 from atum_private.catalog_purchases
    where id=hire.current_purchase_id and status='completed') then failure := 'refunded';
  else
    select * into offer from atum_private.catalog_offers where id=hire.offer_id for share;
    if not offer.active or not exists(select 1 from atum_private.catalog_items
      where kind='agent' and id=hire.item_id and state='listed') then failure := 'offer_unavailable';
    elsif offer.version<>hire.consent_offer_version or offer.price_protons<>hire.consent_price_protons then failure := 'offer_changed';
    end if;
  end if;
  if failure is null then
    begin
      update atum_private.agent_hires set period_start=period_end,period_number=period_number+1,
        period_end=atum_private.hire_month_boundary(billing_anchor,period_number+1) where id=hire.id;
      perform atum_private.charge_agent_hire_period(hire.id,gen_random_uuid());
      return 'renewed';
    exception when raise_exception or object_not_in_prerequisite_state then
      if sqlerrm not in ('insufficient_protons','spending_disabled') then raise; end if;
      failure := sqlerrm;
    end;
  end if;
  update atum_private.agent_hires set renewal_error=failure,
    renewal_enabled=failure in ('insufficient_protons','spending_disabled'),
    next_attempt_at=attempt_time+interval '15 minutes' where id=hire.id;
  return failure;
end;
$$;

-- Top-level scheduler CALL only: PostgreSQL procedures can commit each hire.
-- SECURITY DEFINER or a SET clause would prohibit COMMIT. This invoker routine
-- is owner-only, fully qualifies relations, and exposes no service-role RPC.
create procedure atum.renew_due_agent_hires(batch_size integer default 100)
language plpgsql security invoker as $$
declare entry record; outcome text;
begin
  if batch_size is null or batch_size not between 1 and 100 then raise exception 'invalid_request' using errcode='22023'; end if;
  for entry in select id from atum_private.agent_hires
    where renewal_enabled and next_attempt_at<=now() order by next_attempt_at,id limit batch_size loop
    begin
      outcome := atum_private.renew_agent_hire(entry.id);
    exception when others then
      -- Roll back this customer's attempt, continue the batch, retain a public
      -- retry state. Financial writes in a failed subtransaction never survive.
      update atum_private.agent_hires set renewal_error='renewal_unavailable',
        next_attempt_at=now()+interval '15 minutes' where id=entry.id;
      outcome := 'renewal_unavailable';
      raise warning 'agent hire renewal failed: % (%)',entry.id,sqlstate;
    end;
    -- Release this wallet before touching the next customer, including failures.
    -- A crash leaves completed periods durable; remaining due rows are retried.
    commit;
  end loop;
end;
$$;

-- The original one-time checkout must never sell perpetual agent access.
alter function atum_private.purchase_catalog_for_agent(uuid,uuid,integer,uuid,uuid) rename to purchase_catalog_once;
create function atum_private.purchase_catalog_for_agent(target_user_id uuid,target_offer_id uuid,
  target_offer_version integer,target_idempotency_key uuid,target_assistant_id uuid)
returns jsonb language plpgsql set search_path='' as $$
begin
  if exists(select 1 from atum_private.catalog_offers where id=target_offer_id and kind='agent') then
    raise exception 'feature_unavailable' using errcode='22023'; end if;
  return atum_private.purchase_catalog_once(target_user_id,target_offer_id,target_offer_version,target_idempotency_key,target_assistant_id);
end;
$$;

-- Public metadata names cloud delivery; no private policy leaves the server.
create or replace function atum_private.valid_catalog_source(kind text, source jsonb)
returns boolean language plpgsql immutable set search_path = '' as $$
begin
  -- skill: {type:'hermes_optional', identifier} | {type:'catalog_bundle', sha256}
  -- pet:   {type:'bundled', slug} | {type:'catalog_asset', sha256}
  -- agent: cloud_agent; null remains an unpublished reserved item.
  if kind = 'agent' then return source is null or source='null'::jsonb or source='{"type":"cloud_agent"}'::jsonb; end if;
  if source is null or pg_catalog.jsonb_typeof(source) <> 'object' then return false; end if;
  if kind = 'skill' then
    if source = '{"type":"cloud_skill"}'::jsonb then return true; end if;
    if source->>'type' = 'hermes_optional' then
      return source - array['type','identifier'] = '{}'::jsonb
        and pg_catalog.jsonb_typeof(source->'identifier') = 'string'
        and source->>'identifier' ~ '^[a-z0-9][a-z0-9/_-]{0,127}$';
    end if;
    if source->>'type' = 'catalog_bundle' then
      return source - array['type','sha256'] = '{}'::jsonb
        and pg_catalog.jsonb_typeof(source->'sha256') = 'string'
        and source->>'sha256' ~ '^[a-f0-9]{64}$';
    end if;
    return false;
  end if;
  if kind = 'pet' then
    if source->>'type' = 'bundled' then
      return source - array['type','slug'] = '{}'::jsonb
        and pg_catalog.jsonb_typeof(source->'slug') = 'string'
        and pg_catalog.char_length(pg_catalog.btrim(source->>'slug')) between 1 and 128;
    end if;
    if source->>'type' = 'catalog_asset' then
      return source - array['type','sha256'] = '{}'::jsonb
        and pg_catalog.jsonb_typeof(source->'sha256') = 'string'
        and source->>'sha256' ~ '^[a-f0-9]{64}$';
    end if;
    return false;
  end if;
  return false;
end;
$$;
create or replace function atum.desktop_store_catalog(target_user_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare result jsonb;
begin
  perform atum_private.ensure_proton_wallet(target_user_id);
  select pg_catalog.jsonb_build_object(
    'items', coalesce((
      select pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'kind',i.kind,'id',i.id,'title',i.title,'summary',i.summary,'detail',i.detail,
        'glyph',i.glyph,'accent',i.accent,'source',i.source,
        'featured',i.featured,'sort_order',i.sort_order,
        'offer',case when o.id is null then null else pg_catalog.jsonb_build_object(
          'id',o.id,'version',o.version,'price_protons',o.price_protons,'billing_interval',o.billing_interval) end,
        'hashes',coalesce((
          select pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
            'sha256',h.sha256,'hermes_release',h.hermes_release))
          from atum_private.catalog_item_hashes h
          where h.kind = i.kind and h.item_id = i.id), '[]'::jsonb)
      ) order by i.sort_order, i.id)
      from atum_private.catalog_items i
      left join atum_private.catalog_offers o
        on o.kind = i.kind and o.item_id = i.id and o.active
      where i.state = 'listed'), '[]'::jsonb),
    'entitlements', coalesce((
      select pg_catalog.jsonb_agg(atum_private.catalog_entitlement_projection(e) order by e.granted_at)
      from atum_private.catalog_entitlements e
      where e.user_id = target_user_id and (e.kind <> 'skill' or e.assistant_id is not null)), '[]'::jsonb),
    'available_protons', greatest(0,
      coalesce(w.balance_protons,0) - atum_private.proton_held(target_user_id)))
  into result
  from (select 1) as one_row
  left join atum_private.proton_wallets w on w.user_id = target_user_id;
  return result;
end;
$$;

revoke all on function atum_private.hire_month_boundary(timestamptz,integer),
  atum_private.agent_hire_active(atum_private.agent_hires),atum_private.agent_hire_projection(atum_private.agent_hires),
  atum_private.charge_agent_hire_period(uuid,uuid),atum_private.renew_agent_hire(uuid),
  atum_private.purchase_catalog_for_agent(uuid,uuid,integer,uuid,uuid),atum_private.valid_catalog_source(text,jsonb)
  from public,anon,authenticated,service_role;
revoke all on function atum.desktop_hire_agent(uuid,uuid,uuid,integer,uuid,boolean),
  atum.desktop_cancel_agent_hire(uuid,uuid),atum.desktop_agent_hires(uuid),
  atum.desktop_store_catalog(uuid) from public,anon,authenticated;
grant execute on function atum.desktop_hire_agent(uuid,uuid,uuid,integer,uuid,boolean),
  atum.desktop_cancel_agent_hire(uuid,uuid),atum.desktop_agent_hires(uuid),
  atum.desktop_store_catalog(uuid) to service_role;

revoke all on procedure atum.renew_due_agent_hires(integer) from public,anon,authenticated,service_role;
select cron.schedule('atum-agent-hire-renewals','*/5 * * * *','call atum.renew_due_agent_hires(100)');
