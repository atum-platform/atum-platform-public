-- One skill purchase trains one registered assistant. Pets retain account scope.
-- Historical unassigned skill entitlements remain financial evidence and are
-- excluded from executable grants; no all-agent compatibility entitlement.
alter table atum_private.catalog_purchases add column assistant_id uuid references atum.assistants(id);
alter table atum_private.catalog_entitlements add column assistant_id uuid references atum.assistants(id);
alter table atum_private.catalog_entitlements drop constraint catalog_entitlements_pkey;
alter table atum_private.catalog_entitlements add column entitlement_id uuid not null default gen_random_uuid() primary key;
alter table atum_private.catalog_entitlements add constraint catalog_entitlements_scope_key
  unique nulls not distinct (user_id,kind,item_id,assistant_id);
comment on column atum_private.catalog_entitlements.assistant_id is
  'Required for new skill training; NULL is account-scoped pets or archived pre-training skill evidence.';

-- Bind even already-owned/no-charge outcomes to their whole purchase intent.
create table atum_private.catalog_purchase_requests (
  user_id uuid not null references auth.users(id),
  idempotency_key uuid not null,
  offer_id uuid not null,
  offer_version integer not null,
  assistant_id uuid references atum.assistants(id),
  result jsonb not null,
  created_at timestamptz not null default now(),
  primary key (user_id,idempotency_key)
);
alter table atum_private.catalog_purchase_requests enable row level security;
revoke all on atum_private.catalog_purchase_requests from public,anon,authenticated,service_role;


create or replace function atum_private.catalog_purchase_projection(row_value atum_private.catalog_purchases)
returns jsonb language sql stable set search_path = '' as $$
  select pg_catalog.jsonb_build_object('id',row_value.id,'offer_id',row_value.offer_id,
    'offer_version',row_value.offer_version,'kind',row_value.kind,'assistant_id',row_value.assistant_id,'item_id',row_value.item_id,
    'amount_protons',row_value.amount_protons,'status',row_value.status,
    'created_at',row_value.created_at,'refunded_at',row_value.refunded_at);
$$;

create or replace function atum_private.catalog_entitlement_projection(row_value atum_private.catalog_entitlements)
returns jsonb language sql stable set search_path = '' as $$
  select pg_catalog.jsonb_build_object('kind',row_value.kind,'assistant_id',row_value.assistant_id,
    'assistant_identity_id',(select a.identity_id from atum.assistants a where a.id=row_value.assistant_id),'id',row_value.item_id,
    'state',row_value.state,'granted_at',row_value.granted_at,'revoked_at',row_value.revoked_at,
    'purchase_id',row_value.purchase_id);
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
          'id',o.id,'version',o.version,'price_protons',o.price_protons) end,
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

create or replace function atum_private.purchase_catalog_for_agent(
  target_user_id uuid, target_offer_id uuid, target_offer_version integer, target_idempotency_key uuid, target_assistant_id uuid
) returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  wallet atum_private.proton_wallets%rowtype;
  existing atum_private.catalog_purchases%rowtype;
  offer atum_private.catalog_offers%rowtype;
  entitlement atum_private.catalog_entitlements%rowtype;
  purchase atum_private.catalog_purchases%rowtype;
  available numeric;
begin
  if target_offer_id is null or target_offer_version is null or target_idempotency_key is null then
    raise exception 'invalid_request' using errcode = '22023';
  end if;
  perform atum_private.ensure_proton_wallet(target_user_id);
  insert into atum_private.proton_wallets(user_id) values(target_user_id) on conflict do nothing;
  select * into wallet from atum_private.proton_wallets where user_id = target_user_id for update;

  select * into existing from atum_private.catalog_purchases p
    where p.user_id = target_user_id and p.idempotency_key = target_idempotency_key;
  if existing.id is not null then
    if existing.offer_id <> target_offer_id or existing.offer_version <> target_offer_version
      or existing.assistant_id is distinct from target_assistant_id then
      raise exception 'idempotency_conflict' using errcode = '22023';
    end if;
    select * into entitlement from atum_private.catalog_entitlements e
      where e.purchase_id = existing.id;
    return pg_catalog.jsonb_build_object(
      'outcome',case when existing.status = 'refunded' then 'refunded' else 'completed' end,
      'purchase',atum_private.catalog_purchase_projection(existing),
      'entitlement',case when entitlement.purchase_id is null then null
        else atum_private.catalog_entitlement_projection(entitlement) end);
  end if;

  select * into offer from atum_private.catalog_offers o where o.id = target_offer_id;
  if offer.id is null or not offer.active or offer.item_id is null or not exists(
    select 1 from atum_private.catalog_items i
    where i.kind = offer.kind and i.id = offer.item_id and i.state = 'listed') then
    raise exception 'offer_unavailable' using errcode = '22023';
  end if;
  if offer.kind = 'skill' then
    if target_assistant_id is null or not exists(
      select 1 from atum.assistants a where a.id = target_assistant_id
        and a.owner_user_id = target_user_id and a.status = 'active' and a.identity_id is not null
    ) then raise exception 'denied' using errcode='42501'; end if;
  elsif target_assistant_id is not null then
    raise exception 'invalid_request' using errcode='22023';
  end if;
  if offer.version <> target_offer_version then
    return pg_catalog.jsonb_build_object('outcome','offer_changed',
      'offer',pg_catalog.jsonb_build_object('id',offer.id,'version',offer.version,
        'price_protons',offer.price_protons));
  end if;
  select * into entitlement from atum_private.catalog_entitlements e
    where e.user_id = target_user_id and e.kind = offer.kind and e.item_id = offer.item_id
      and e.state = 'active' and e.assistant_id is not distinct from target_assistant_id;
  if entitlement.purchase_id is not null then
    return pg_catalog.jsonb_build_object('outcome','already_owned',
      'entitlement',atum_private.catalog_entitlement_projection(entitlement),
      'purchase',null);
  end if;
  -- The commercial switch gates paid debits only; free acquisitions always
  -- work (review finding: catalog debits ignored spending_enabled).
  if offer.price_protons > 0 and not coalesce((
    select s.spending_enabled from atum_private.proton_commercial_settings s where s.singleton
  ), false) then
    raise exception 'feature_unavailable' using errcode = '55000';
  end if;
  available := greatest(0, wallet.balance_protons - atum_private.proton_held(target_user_id));
  if offer.price_protons > available then
    raise exception 'insufficient_protons' using errcode = '22023';
  end if;

  insert into atum_private.catalog_purchases(
    user_id,idempotency_key,offer_id,offer_version,kind,item_id,amount_protons,assistant_id)
  values(target_user_id,target_idempotency_key,offer.id,offer.version,
    offer.kind,offer.item_id,offer.price_protons,target_assistant_id)
  returning * into purchase;
  if offer.price_protons > 0 then
    insert into atum_private.proton_catalog_debits(purchase_id,user_id,amount_protons)
      values(purchase.id,target_user_id,offer.price_protons);
    update atum_private.proton_wallets w set balance_protons = w.balance_protons - offer.price_protons
      where w.user_id = target_user_id;
  end if;
  -- A refunded item can be bought again (review B7): the only entitlement row
  -- that can conflict here is revoked — an active one returned already_owned
  -- above, all of it under the wallet lock — so reactivate it against the new
  -- purchase instead of dying on the ownership primary key.
  insert into atum_private.catalog_entitlements(user_id,kind,item_id,purchase_id,state,assistant_id)
    values(target_user_id,offer.kind,offer.item_id,purchase.id,'active',target_assistant_id)
    on conflict on constraint catalog_entitlements_scope_key do update set
      purchase_id = excluded.purchase_id, state = 'active',
      granted_at = pg_catalog.now(), revoked_at = null
    returning * into entitlement;
  return pg_catalog.jsonb_build_object('outcome','completed',
    'purchase',atum_private.catalog_purchase_projection(purchase),
    'entitlement',atum_private.catalog_entitlement_projection(entitlement),
    'wallet',pg_catalog.jsonb_build_object('available_protons',greatest(0,
      wallet.balance_protons - offer.price_protons - atum_private.proton_held(target_user_id))));
end;
$$;

create or replace function atum.desktop_catalog_entitlements(target_user_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  if not atum.public_managed_subject_eligible(target_user_id) then
    raise exception 'denied' using errcode = '42501';
  end if;
  return pg_catalog.jsonb_build_object('account_id',target_user_id,
    'entitlements',coalesce((
      select pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'kind',e.kind,'id',e.item_id,'state',e.state,'granted_at',e.granted_at,
        'assistant_id',e.assistant_id,'assistant_identity_id',
        (select a.identity_id from atum.assistants a where a.id=e.assistant_id))
        order by e.granted_at)
      from atum_private.catalog_entitlements e
      where e.user_id = target_user_id and (e.kind <> 'skill' or e.assistant_id is not null)), '[]'::jsonb),
    'catalog_owned',coalesce((
      select pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'kind',i.kind,'id',i.id,
        'identifier',atum_private.catalog_item_identifier(i.kind,i.id,i.source),
        'delivery',case when i.source->>'type'='cloud_skill' then 'cloud' else 'local' end,
        'hashes',coalesce((
          select pg_catalog.jsonb_agg(h.sha256 order by h.sha256)
          from atum_private.catalog_item_hashes h
          where h.kind = i.kind and h.item_id = i.id), '[]'::jsonb))
        order by i.kind, i.id)
      from atum_private.catalog_items i), '[]'::jsonb));
end;
$$;


-- Remove the old callable signature rather than providing an account-wide skill fallback.
drop function atum.desktop_purchase_catalog_item(uuid,uuid,integer,uuid);
create function atum.desktop_purchase_catalog_item(
  target_user_id uuid, target_offer_id uuid, target_offer_version integer,
  target_idempotency_key uuid, target_assistant_id uuid default null
) returns jsonb language plpgsql security definer set search_path='' as $$
declare prior atum_private.catalog_purchase_requests%rowtype; result jsonb; current_purchase jsonb;
 current_entitlement atum_private.catalog_entitlements%rowtype;
begin
  if not atum.public_managed_subject_eligible(target_user_id) then
    raise exception 'denied' using errcode='42501';
  end if;
  if target_offer_id is null or target_offer_version is null or target_offer_version < 1
    or target_idempotency_key is null then raise exception 'invalid_request' using errcode='22023'; end if;
  perform atum_private.ensure_proton_wallet(target_user_id);
  insert into atum_private.proton_wallets(user_id) values(target_user_id) on conflict do nothing;
  perform 1 from atum_private.proton_wallets where user_id=target_user_id for update;
  select * into prior from atum_private.catalog_purchase_requests
    where user_id=target_user_id and idempotency_key=target_idempotency_key;
  if found then
    if prior.offer_id <> target_offer_id or prior.offer_version <> target_offer_version
      or prior.assistant_id is distinct from target_assistant_id then
      raise exception 'idempotency_conflict' using errcode='22023';
    end if;
    if prior.result->'purchase'->>'id' is not null then
      current_purchase := atum.desktop_catalog_purchase(target_user_id,(prior.result->'purchase'->>'id')::uuid);
      return prior.result || current_purchase || jsonb_build_object('outcome',
        case when current_purchase->'purchase'->>'status'='refunded' then 'refunded' else 'completed' end);
    end if;
    if prior.result->>'outcome'='already_owned' then
      select * into current_entitlement from atum_private.catalog_entitlements
        where user_id=target_user_id and assistant_id is not distinct from target_assistant_id
          and kind=prior.result->'entitlement'->>'kind' and item_id=prior.result->'entitlement'->>'id';
      return prior.result || jsonb_build_object('entitlement',
        case when current_entitlement.entitlement_id is null then null
          else atum_private.catalog_entitlement_projection(current_entitlement) end);
    end if;
    return prior.result;
  end if;
  result := atum_private.purchase_catalog_for_agent(target_user_id,target_offer_id,
    target_offer_version,target_idempotency_key,target_assistant_id);
  insert into atum_private.catalog_purchase_requests(user_id,idempotency_key,offer_id,offer_version,assistant_id,result)
    values(target_user_id,target_idempotency_key,target_offer_id,target_offer_version,target_assistant_id,result);
  return result;
end;
$$;
revoke all on function atum_private.purchase_catalog_for_agent(uuid,uuid,integer,uuid,uuid)
  from public,anon,authenticated,service_role;
revoke all on function atum.desktop_purchase_catalog_item(uuid,uuid,integer,uuid,uuid) from public,anon,authenticated;
grant execute on function atum.desktop_purchase_catalog_item(uuid,uuid,integer,uuid,uuid) to service_role;


-- A cloud skill exposes public catalog metadata, never an installable body.
create or replace function atum_private.valid_catalog_source(kind text, source jsonb)
returns boolean language plpgsql immutable set search_path = '' as $$
begin
  -- skill: {type:'hermes_optional', identifier} | {type:'catalog_bundle', sha256}
  -- pet:   {type:'bundled', slug} | {type:'catalog_asset', sha256}
  -- agent: null (reserved)
  if kind = 'agent' then return source is null; end if;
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
create table atum_private.protected_skill_revisions (
  skill_id text not null,
  revision integer not null check(revision > 0),
  kind text not null default 'skill' check(kind='skill'),
  instructions text not null check(octet_length(instructions) between 1 and 16384),
  published_at timestamptz not null default now(),
  primary key(skill_id,revision),
  foreign key(kind,skill_id) references atum_private.catalog_items(kind,id)
);
create trigger protected_skill_revisions_immutable before update or delete
  on atum_private.protected_skill_revisions for each row execute function atum.guard_action_append_only();
create table atum_private.agent_training_tasks (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id),
  assistant_id uuid not null references atum.assistants(id),
  conversation_id text not null check(conversation_id ~ '^[A-Za-z0-9][A-Za-z0-9._:-]{0,255}$'),
  skill_id text not null,
  skill_revision integer not null,
  created_at timestamptz not null default now(),
  unique(user_id,assistant_id,conversation_id),
  foreign key(skill_id,skill_revision) references atum_private.protected_skill_revisions(skill_id,revision)
);
create trigger agent_training_tasks_immutable before update or delete
  on atum_private.agent_training_tasks for each row execute function atum.guard_action_append_only();
alter table atum_private.protected_skill_revisions enable row level security;
alter table atum_private.agent_training_tasks enable row level security;
revoke all on atum_private.protected_skill_revisions,atum_private.agent_training_tasks
 from public,anon,authenticated,service_role;

create function atum.publish_protected_skill_revision(target_skill_id text, private_instructions text)
returns integer language plpgsql security definer set search_path='' as $$
declare next_revision integer;
begin
  perform 1 from atum_private.catalog_items where kind='skill' and id=target_skill_id
    and source='{"type":"cloud_skill"}'::jsonb for update;
  if not found then raise exception 'not_found' using errcode='P0002'; end if;
  select coalesce(max(revision),0)+1 into next_revision from atum_private.protected_skill_revisions
    where skill_id=target_skill_id;
  -- Same-source retries do not mint a new version after a lost response.
  if exists(select 1 from atum_private.protected_skill_revisions
    where skill_id=target_skill_id and revision=next_revision-1 and instructions=private_instructions) then
    return next_revision-1;
  end if;
  insert into atum_private.protected_skill_revisions(skill_id,revision,instructions)
    values(target_skill_id,next_revision,private_instructions);
  return next_revision;
end;
$$;

create function atum.desktop_start_training_task(
 target_user_id uuid,target_assistant_id uuid,target_conversation_id text,target_skill_id text
) returns jsonb language plpgsql security definer set search_path='' as $$
declare task atum_private.agent_training_tasks%rowtype; selected_revision integer; identity uuid;
begin
  if not atum.public_managed_subject_eligible(target_user_id) then raise exception 'denied' using errcode='42501'; end if;
  select a.identity_id into identity from atum.assistants a
    where a.id=target_assistant_id and a.owner_user_id=target_user_id and a.status='active' and a.identity_id is not null for share;
  if identity is null then raise exception 'denied' using errcode='42501'; end if;
  perform 1 from atum_private.catalog_entitlements e where e.user_id=target_user_id
    and e.assistant_id=target_assistant_id and e.kind='skill' and e.item_id=target_skill_id and e.state='active' for share;
  if not found then raise exception 'training_required' using errcode='42501'; end if;
  select max(revision) into selected_revision from atum_private.protected_skill_revisions where skill_id=target_skill_id;
  if selected_revision is null then raise exception 'skill_unavailable' using errcode='55000'; end if;
  insert into atum_private.agent_training_tasks(user_id,assistant_id,conversation_id,skill_id,skill_revision)
    values(target_user_id,target_assistant_id,target_conversation_id,target_skill_id,selected_revision)
    on conflict(user_id,assistant_id,conversation_id) do nothing;
  select * into task from atum_private.agent_training_tasks where user_id=target_user_id
    and assistant_id=target_assistant_id and conversation_id=target_conversation_id;
  if task.skill_id <> target_skill_id then raise exception 'training_task_conflict' using errcode='22023'; end if;
  return jsonb_build_object('task_id',task.id,'assistant_id',task.assistant_id,
    'assistant_identity_id',identity,'conversation_id',task.conversation_id,'skill_id',task.skill_id);
end;
$$;

-- Service-only provider seam: validate live ownership before revealing a body.
-- Clients receive desktop_start_training_task's descriptor, never this result.
create function atum.resolve_training_task(
 target_user_id uuid,target_identity_id uuid,target_conversation_id text,target_task_id uuid default null
) returns jsonb language plpgsql security definer set search_path='' as $$
declare task atum_private.agent_training_tasks%rowtype; selected_assistant uuid; private_body text;
begin
  if not atum.public_managed_subject_eligible(target_user_id) then raise exception 'denied' using errcode='42501'; end if;
  select a.id into selected_assistant from atum.assistants a where a.owner_user_id=target_user_id
    and a.identity_id=target_identity_id and a.status='active';
  if selected_assistant is null then raise exception 'denied' using errcode='42501'; end if;
  select * into task from atum_private.agent_training_tasks where user_id=target_user_id
    and assistant_id=selected_assistant and conversation_id=target_conversation_id;
  if task.id is null then
    if target_task_id is not null then raise exception 'training_task_invalid' using errcode='42501'; end if;
    return null;
  end if;
  if target_task_id is not null and task.id<>target_task_id then raise exception 'training_task_invalid' using errcode='42501'; end if;
  perform 1 from atum_private.catalog_entitlements where user_id=target_user_id
    and assistant_id=selected_assistant and kind='skill' and item_id=task.skill_id and state='active';
  if not found then raise exception 'training_required' using errcode='42501'; end if;
  select instructions into private_body from atum_private.protected_skill_revisions
    where skill_id=task.skill_id and revision=task.skill_revision;
  return jsonb_build_object('task_id',task.id,'instructions',private_body);
end;
$$;
revoke all on function atum.publish_protected_skill_revision(text,text),
 atum.desktop_start_training_task(uuid,uuid,text,text),atum.resolve_training_task(uuid,uuid,text,uuid)
 from public,anon,authenticated;
grant execute on function atum.publish_protected_skill_revision(text,text),
 atum.desktop_start_training_task(uuid,uuid,text,text),atum.resolve_training_task(uuid,uuid,text,uuid) to service_role;
