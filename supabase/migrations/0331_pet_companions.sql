-- A pet is its own companion identity: owner-private personality, a rolling
-- eight-turn memory, one short summary and a quiet daily chat count. It is not
-- an assistant, has no principal, room, tools or access to owner data. Chat
-- dispatches through one closed managed alias ("pet" -> Gemini 2.5 Flash on the
-- proven Google Vertex route) and holds/settles on the owner principal's
-- Proton ledger, the same allowance pool the Matrix client already spends.
--
-- Ownership follows the pet itself: a personal pet is visible in the Matrix
-- pet list through atum_private.account_pets.owner_principal (0171), so the
-- companion row and every check accept that principal. The legacy account CAS
-- stays accepted for older desktop rows; a companion row is keyed by exactly
-- one of the two owner columns.

create function atum_private.valid_pet_chat_turns(value jsonb)
returns boolean language sql immutable set search_path='' as $$
  select coalesce(
    jsonb_typeof(value)='array'
    and jsonb_array_length(value)<=8
    and not exists(
      select 1
      from jsonb_array_elements(value) turn
      where case
        when jsonb_typeof(turn)<>'object' then true
        else (select count(*) from jsonb_object_keys(turn))<>3
          or not (turn ? 'role' and turn ? 'text' and turn ? 'at')
          or jsonb_typeof(turn->'role')<>'string'
          or turn->>'role' not in ('user','pet')
          or jsonb_typeof(turn->'text')<>'string'
          or char_length(turn->>'text')>case when turn->>'role'='user' then 500 else 240 end
          or jsonb_typeof(turn->'at')<>'string'
          or (turn->>'at')!~'^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}([.][0-9]{1,6})?(Z|[+-][0-9]{2}:[0-9]{2})$'
      end
    ),
    false)
$$;

-- The recorded action must match exactly what the Shell may send back, so a
-- replay can project it without trusting the row.
create function atum_private.valid_pet_chat_action(value jsonb)
returns boolean language sql immutable set search_path='' as $$
  select case when jsonb_typeof(value)='object' then coalesce((
    ((value->>'action') in ('sit','lounge','sleep','jump','wave')
      and (select count(*) from jsonb_object_keys(value))=1)
    or ((value->>'action')='go' and (value->>'place')='center'
      and (select count(*) from jsonb_object_keys(value))=2)
  ),false) else false end
$$;

create table atum_private.pet_companions (
  account_id uuid references auth.users(id) on delete cascade,
  owner_principal uuid references atum.principals(id) on delete cascade,
  pet_key text not null check (pet_key ~ '^(bundled:(gigi|cookie|mochi|bailey)|personal:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$'),
  -- The Shell caps these with capTextBytes (apps/shell/src/lib/pet-chat.ts);
  -- octet_length counts UTF-8 octets, which is what those columns store.
  personality text not null default '' check (octet_length(personality)<=4000),
  memory_summary text not null default '' check (octet_length(memory_summary)<=2400),
  recent jsonb not null default '[]'::jsonb check (atum_private.valid_pet_chat_turns(recent)),
  last_message_id uuid,
  last_action jsonb check (last_action is null or atum_private.valid_pet_chat_action(last_action)),
  messages_today integer not null default 0 check (messages_today between 0 and 200),
  message_day date not null default ((now() at time zone 'Asia/Ho_Chi_Minh')::date),
  updated_at timestamptz not null default now(),
  constraint pet_companions_one_owner check (num_nonnulls(account_id,owner_principal)=1)
);
create unique index pet_companions_owner_key on atum_private.pet_companions(
  coalesce(account_id,owner_principal),pet_key);
alter table atum_private.pet_companions enable row level security;
revoke all on atum_private.pet_companions from public,anon,authenticated,service_role;

-- A Matrix owner is a live human principal; the legacy desktop owner is an
-- auth user that has no principal (0135: the two are never the same identity).
create function atum_private.pet_chat_owner(p_owner uuid)
returns text language sql stable security definer set search_path='' as $$
  select case
    when p_owner is null then null
    when exists(select 1 from atum.principals p
      where p.id=p_owner and p.kind='human' and p.state='active') then 'principal'
    when exists(select 1 from auth.users u where u.id=p_owner) then 'account'
  end
$$;

create function atum_private.pet_chat_owns(p_owner uuid,p_pet_key text)
returns boolean language sql stable security definer set search_path='' as $$
  select case
    when p_owner is null or p_pet_key is null then false
    when atum_private.pet_chat_owner(p_owner) is null then false
    when p_pet_key in ('bundled:gigi','bundled:cookie','bundled:mochi','bundled:bailey') then true
    when p_pet_key ~ '^personal:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then exists(
      select 1 from atum_private.account_pets p
      where p.deleted_at is null
        and p.pet_id=substr(p_pet_key,10)::uuid
        and (p.account_id=p_owner or p.owner_principal=p_owner)
    )
    else false
  end
$$;

-- One read model for context, record and personality writes. A missing row is
-- a zero-state view; reading never creates a companion.
create function atum_private.pet_chat_view(p_owner uuid,p_pet_key text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare companion atum_private.pet_companions%rowtype; pet atum_private.account_pets%rowtype;
  kind text:=split_part(p_pet_key,':',1); value text:=substr(p_pet_key,length(split_part(p_pet_key,':',1))+2);
  pet_name text; pet_description text; today date:=(now() at time zone 'Asia/Ho_Chi_Minh')::date;
begin
  if kind='personal' and value ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    select * into pet from atum_private.account_pets
      where pet_id=value::uuid and deleted_at is null
        and (account_id=p_owner or owner_principal=p_owner);
    pet_name:=pet.display_name;
    pet_description:=pet.description;
  else
    pet_name:=case value when 'gigi' then 'Gigi' when 'cookie' then 'Cookie'
      when 'mochi' then 'Mochi' when 'bailey' then 'Bailey' else '' end;
    pet_description:=case value when 'gigi' then 'Maltese' when 'cookie' then 'Yorkshire terrier'
      when 'mochi' then 'Bichon' when 'bailey' then 'Bernese Mountain Dog' else '' end;
  end if;
  select * into companion from atum_private.pet_companions
    where coalesce(account_id,owner_principal)=p_owner and pet_key=p_pet_key;
  return jsonb_build_object(
    'pet_key',p_pet_key,
    'display_name',coalesce(pet_name,''),
    'description',coalesce(pet_description,''),
    'personality',coalesce(companion.personality,''),
    'memory_summary',coalesce(companion.memory_summary,''),
    'recent',coalesce(companion.recent,'[]'::jsonb),
    'last_message_id',companion.last_message_id,
    'last_action',companion.last_action,
    'messages_today',case when companion.account_id is null and companion.owner_principal is null
      or companion.message_day<>today
      then 0 else companion.messages_today end,
    'daily_cap',200,
    'allowed',case when companion.account_id is null and companion.owner_principal is null
      or companion.message_day<>today
      then true else companion.messages_today<200 end
  );
end $$;

create function atum.pet_chat_context(p_owner uuid,p_pet_key text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  if p_owner is null or p_pet_key is null then
    raise exception 'invalid_pet_key' using errcode='22023';
  end if;
  if not atum_private.pet_chat_owns(p_owner,p_pet_key) then
    raise exception 'pet_not_found' using errcode='P0002';
  end if;
  return atum_private.pet_chat_view(p_owner,p_pet_key);
end $$;

create function atum.pet_chat_personality_write(p_owner uuid,p_pet_key text,p_personality text)
returns jsonb language plpgsql volatile security definer set search_path='' as $$
begin
  if p_owner is null or p_pet_key is null or p_personality is null
    or octet_length(p_personality)>4000 then
    raise exception 'invalid_pet_personality' using errcode='22023';
  end if;
  if not atum_private.pet_chat_owns(p_owner,p_pet_key) then
    raise exception 'pet_not_found' using errcode='P0002';
  end if;
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(p_owner::text||':'||p_pet_key,331));
  if atum_private.pet_chat_owner(p_owner)='principal' then
    insert into atum_private.pet_companions(owner_principal,pet_key,personality)
      values(p_owner,p_pet_key,p_personality)
      on conflict(coalesce(account_id,owner_principal),pet_key)
      do update set personality=excluded.personality,updated_at=now();
  else
    insert into atum_private.pet_companions(account_id,pet_key,personality)
      values(p_owner,p_pet_key,p_personality)
      on conflict(coalesce(account_id,owner_principal),pet_key)
      do update set personality=excluded.personality,updated_at=now();
  end if;
  return atum_private.pet_chat_view(p_owner,p_pet_key);
end $$;

-- Claim the one lazy personality generation for a pet. The advisory lock and
-- the row lock serialize first messages on the same pet, so a second chat
-- adopts the first claim's personality instead of paying for another model
-- call. A claimed row stores the deterministic fallback immediately; the
-- winner overwrites it only after its generation succeeds.
create function atum.pet_chat_personality_claim(p_owner uuid,p_pet_key text,p_fallback text)
returns jsonb language plpgsql volatile security definer set search_path='' as $$
declare companion atum_private.pet_companions%rowtype;
begin
  if p_owner is null or p_pet_key is null or p_fallback is null
    or octet_length(p_fallback) not between 1 and 4000 then
    raise exception 'invalid_pet_personality' using errcode='22023';
  end if;
  if not atum_private.pet_chat_owns(p_owner,p_pet_key) then
    raise exception 'pet_not_found' using errcode='P0002';
  end if;
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(p_owner::text||':'||p_pet_key,331));
  select * into companion from atum_private.pet_companions
    where coalesce(account_id,owner_principal)=p_owner and pet_key=p_pet_key for update;
  if companion.personality<>'' then
    return jsonb_build_object('claimed',false,'personality',companion.personality);
  end if;
  if companion.pet_key is not null then
    update atum_private.pet_companions set personality=p_fallback,updated_at=now()
      where coalesce(account_id,owner_principal)=p_owner and pet_key=p_pet_key;
  elsif atum_private.pet_chat_owner(p_owner)='principal' then
    insert into atum_private.pet_companions(owner_principal,pet_key,personality)
      values(p_owner,p_pet_key,p_fallback);
  else
    insert into atum_private.pet_companions(account_id,pet_key,personality)
      values(p_owner,p_pet_key,p_fallback);
  end if;
  return jsonb_build_object('claimed',true,'personality',p_fallback);
end $$;

create function atum.pet_chat_record(
  p_owner uuid,p_pet_key text,p_message_id uuid,p_user text,p_pet text,p_action jsonb,p_memory text
)
returns jsonb language plpgsql volatile security definer set search_path='' as $$
declare companion atum_private.pet_companions%rowtype;
  today date:=(now() at time zone 'Asia/Ho_Chi_Minh')::date;
  at_text text:=to_char(clock_timestamp() at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"');
  added jsonb; kept jsonb;
begin
  if p_owner is null or p_pet_key is null or p_message_id is null
    or p_user is null or char_length(p_user) not between 1 and 500
    or p_pet is null or char_length(p_pet) not between 1 and 240
    or (p_memory is not null and char_length(p_memory)>600) then
    raise exception 'invalid_pet_chat' using errcode='22023';
  end if;
  if p_action is not null then
    if not atum_private.valid_pet_chat_action(p_action) then
      raise exception 'invalid_pet_action' using errcode='22023';
    end if;
  end if;
  if not atum_private.pet_chat_owns(p_owner,p_pet_key) then
    raise exception 'pet_not_found' using errcode='P0002';
  end if;
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(p_owner::text||':'||p_pet_key,331));
  if atum_private.pet_chat_owner(p_owner)='principal' then
    insert into atum_private.pet_companions(owner_principal,pet_key)
      values(p_owner,p_pet_key)
      on conflict(coalesce(account_id,owner_principal),pet_key) do nothing;
  else
    insert into atum_private.pet_companions(account_id,pet_key)
      values(p_owner,p_pet_key)
      on conflict(coalesce(account_id,owner_principal),pet_key) do nothing;
  end if;
  select * into companion from atum_private.pet_companions
    where coalesce(account_id,owner_principal)=p_owner and pet_key=p_pet_key for update;
  if companion.last_message_id=p_message_id then
    return atum_private.pet_chat_view(p_owner,p_pet_key);
  end if;
  if companion.message_day<>today then
    companion.messages_today:=0;
    companion.message_day:=today;
  end if;
  if companion.messages_today>=200 then
    raise exception 'pet_daily_limit' using errcode='22023';
  end if;
  added:=jsonb_build_array(
    jsonb_build_object('role','user','text',p_user,'at',at_text),
    jsonb_build_object('role','pet','text',p_pet,'at',at_text)
  );
  select coalesce(jsonb_agg(turn order by ord),'[]'::jsonb) into kept
    from (
      select turn,ord from jsonb_array_elements(companion.recent||added) with ordinality item(turn,ord)
      order by ord desc limit 8
    ) newest;
  update atum_private.pet_companions set
    recent=kept,
    memory_summary=case when p_memory is null then memory_summary else p_memory end,
    last_message_id=p_message_id,
    last_action=p_action,
    messages_today=companion.messages_today+1,
    message_day=today,
    updated_at=now()
    where coalesce(account_id,owner_principal)=p_owner and pet_key=p_pet_key;
  return atum_private.pet_chat_view(p_owner,p_pet_key);
end $$;

create function atum_private.pet_chat_forget() returns trigger
language plpgsql security definer set search_path='' as $$
begin
  if tg_op='DELETE' then
    delete from atum_private.pet_companions
      where coalesce(account_id,owner_principal)=coalesce(old.account_id,old.owner_principal)
        and pet_key='personal:'||old.pet_id::text;
    return old;
  end if;
  delete from atum_private.pet_companions
    where coalesce(account_id,owner_principal)=coalesce(new.account_id,new.owner_principal)
      and pet_key='personal:'||new.pet_id::text;
  return new;
end $$;
create trigger account_pets_forget_companion after delete on atum_private.account_pets
  for each row execute function atum_private.pet_chat_forget();
create trigger account_pets_forget_companion_on_soft_delete after update of deleted_at on atum_private.account_pets
  for each row when (new.deleted_at is not null and old.deleted_at is null)
  execute function atum_private.pet_chat_forget();

-- One closed managed alias, priced at the protected Google route's list price.
-- It is never added to the Matrix model catalog or any user picker.
alter table atum.owner_managed_model_aliases
  drop constraint owner_managed_model_aliases_access_alias_check,
  add constraint owner_managed_model_aliases_access_alias_check
    check (access_alias in ('binh-minh','nguyet-thuc','nhat-thuc','pet')),
  drop constraint owner_managed_model_aliases_sort_order_check,
  add constraint owner_managed_model_aliases_sort_order_check
    check (sort_order between 1 and 4);

insert into atum.owner_managed_model_aliases(
  access_alias,display_name,display_version,alias_version,provider,provider_route,provider_model,
  provider_price_book_version,rate_cache_hit_100_picodollars,rate_cache_miss_100_picodollars,
  rate_output_100_picodollars,max_aggregate_input_tokens,max_aggregate_output_tokens,
  max_provider_calls,max_aggregate_request_bytes,sort_order,updated_reason
) values(
  'pet','Pet','1.0','pet-2026-10-27.2','openrouter','google-vertex/global','google/gemini-2.5-flash',
  'gemini-2.5-flash-2026-10-27-usd',3000,3000,25000,4000,160,1,16000,4,'pet_companion_chat'
);

-- The alias rates are the only price source. A Matrix owner holds the same
-- 32,000-token worst-case quote the managed path uses (10,000 micro-USD at the
-- pet rates) on the principal's own Proton ledger before dispatch, then settles
-- to the provider's actual cost. Nothing else can charge a pet turn.
--
-- The daily cap is re-checked here, under the pet's advisory lock, because the
-- Shell's context read is only advisory: two chats at 199 could otherwise both
-- hold and pay before the second record is refused. A refused cap places no
-- hold. The hold's idempotency memo carries the pet key, so one request id can
-- never replay another pet's turn.
create function atum.pet_chat_turn_begin(p_owner uuid,p_request uuid,p_pet_key text)
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC' as $$
declare alias_row atum.owner_managed_model_aliases%rowtype; settings atum_private.proton_commercial_settings%rowtype;
  quote bigint; protons numeric; micro_protons bigint; held jsonb;
begin
  if p_owner is null or p_request is null or p_pet_key is null then
    raise exception 'invalid_request' using errcode='22023';
  end if;
  if not exists(select 1 from atum.principals p where p.id=p_owner and p.kind='human' and p.state='active') then
    raise exception 'matrix_denied' using errcode='42501';
  end if;
  if not atum_private.pet_chat_owns(p_owner,p_pet_key) then
    raise exception 'pet_not_found' using errcode='P0002';
  end if;
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(p_owner::text||':'||p_pet_key,331));
  if exists(select 1 from atum_private.pet_companions c
      where coalesce(c.account_id,c.owner_principal)=p_owner and c.pet_key=p_pet_key
        and c.message_day=(now() at time zone 'Asia/Ho_Chi_Minh')::date
        and c.messages_today>=200) then
    raise exception 'pet_daily_limit' using errcode='22023';
  end if;
  if not (select dispatch_enabled from atum.owner_managed_model_control where singleton)
    or not (select spending_enabled from atum_private.proton_commercial_settings where singleton) then
    raise exception 'managed_model_disabled' using errcode='55000';
  end if;
  select * into settings from atum_private.proton_commercial_settings where singleton for share;
  select * into alias_row from atum.owner_managed_model_aliases where access_alias='pet' and enabled for share;
  if alias_row.access_alias is null then
    raise exception 'managed_model_unavailable' using errcode='22023';
  end if;
  quote:=atum.owner_managed_turn_hold_microcredits(alias_row.rate_cache_miss_100_picodollars,
    alias_row.rate_output_100_picodollars,alias_row.max_aggregate_output_tokens);
  protons:=ceil(atum_private.proton_charge(quote,settings.usd_vnd_rate,settings.ai_markup_bps));
  micro_protons:=(protons*1000000)::bigint;
  begin
    held:=ledger.hold(p_owner,micro_protons,'usage','pet-chat:'||p_pet_key||':'||p_request::text);
  exception when sqlstate 'P0001' then
    if sqlerrm='ledger_insufficient_protons' then
      raise exception 'insufficient_protons' using errcode='22023';
    end if;
    raise;
  end;
  if not exists(select 1 from ledger.holds h where h.id=(held->>'hold')::uuid
      and h.principal=p_owner and h.state='open') then
    raise exception 'managed_model_unavailable' using errcode='22023';
  end if;
  return jsonb_build_object(
    'hold',(held->>'hold')::uuid,
    'quoted_micro_protons',micro_protons,
    'quoted_microcredits',quote,
    'provider',alias_row.provider,
    'provider_model',alias_row.provider_model,
    'provider_route',alias_row.provider_route,
    'rate_cache_miss_100_picodollars',alias_row.rate_cache_miss_100_picodollars,
    'rate_output_100_picodollars',alias_row.rate_output_100_picodollars,
    'max_output_tokens',alias_row.max_aggregate_output_tokens
  );
end $$;

-- Settle the held turn to the provider's actual cost (micro-USD), capped at the
-- hold. A provider failure or an unreadable answer releases the whole hold; the
-- request key makes a lost response replay instead of charging twice.
create function atum.pet_chat_turn_settle(p_owner uuid,p_request uuid,p_pet_key text,p_hold uuid,p_cost_micro_usd bigint)
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC' as $$
declare held ledger.holds%rowtype; settings atum_private.proton_commercial_settings%rowtype;
  charge numeric; micro_protons bigint; result jsonb;
begin
  if p_owner is null or p_request is null or p_pet_key is null or p_hold is null then
    raise exception 'invalid_request' using errcode='22023';
  end if;
  select * into held from ledger.holds where id=p_hold for update;
  if not found or held.principal<>p_owner or held.purpose<>'usage' then
    raise exception 'pet_chat_hold_invalid' using errcode='P0002';
  end if;
  if p_cost_micro_usd is null or p_cost_micro_usd<0 then
    result:=ledger.release(p_hold,'pet-chat:'||p_pet_key||':'||p_request::text||':release');
    return jsonb_build_object('state','released','charged_micro_protons',0);
  end if;
  select * into settings from atum_private.proton_commercial_settings where singleton;
  charge:=ceil(atum_private.proton_charge(p_cost_micro_usd,settings.usd_vnd_rate,settings.ai_markup_bps));
  micro_protons:=least(held.amount,(charge*1000000)::bigint);
  result:=ledger.settle_usage(p_hold,micro_protons,'pet-chat:'||p_pet_key||':'||p_request::text||':settle');
  return jsonb_build_object('state','settled','charged_micro_protons',micro_protons);
end $$;

-- `pet` is a companion alias, never an agent execution candidate. Keep the
-- closed agent selector byte-identical except for this one exclusion.
create or replace function atum.execution_model_options(target_user_id uuid,target_identity_id uuid,
 target_conversation_id text,target_task_id uuid,target_workspace_protected boolean)
returns jsonb language plpgsql security definer set search_path='' as $$
declare task atum_private.managed_execution_tasks%rowtype; pin atum_private.execution_model_pins%rowtype;
 policies jsonb; candidates jsonb; denials jsonb;
begin
 task:=atum_private.authorized_execution_task(target_user_id,target_identity_id,target_conversation_id,target_task_id);
 if task.id is null then return null; end if;
 select * into pin from atum_private.execution_model_pins where task_id=task.id;
 select coalesce(jsonb_agg(model_policy order by case when kind='skill' then 0 else 1 end),'[]'::jsonb) into policies
 from atum_private.protected_catalog_revisions where (kind='skill' and item_id=task.skill_id and revision=task.skill_revision)
   or (kind='agent' and item_id=task.agent_item_id and revision=task.agent_revision);
 select coalesce(jsonb_agg(atum_private.execution_model_candidate(alias) order by alias.access_alias),'[]'::jsonb) into candidates
 from atum.owner_managed_model_aliases alias where alias.enabled and alias.access_alias<>'pet'
   and atum_private.managed_funding_denial(target_user_id,alias.access_alias) is null
   and (not target_workspace_protected or (alias.provider='openrouter' and alias.provider_route='google-vertex/global'
     and alias.provider_model='google/gemini-2.5-flash'));
 select coalesce(jsonb_object_agg(access_alias,reason),'{}'::jsonb) into denials from (
   select alias.access_alias,case when not alias.enabled then 'managed_model_disabled'
     when atum_private.managed_funding_denial(target_user_id,alias.access_alias) is not null
       then atum_private.managed_funding_denial(target_user_id,alias.access_alias)
     when target_workspace_protected and (alias.provider='openrouter' and alias.provider_route='google-vertex/global'
       and alias.provider_model='google/gemini-2.5-flash') is not true then 'workspace_route_required' end reason
   from atum.owner_managed_model_aliases alias where alias.access_alias<>'pet'
 ) denied where reason is not null;
 return jsonb_build_object('taskId',task.id,'policies',policies,'candidates',candidates,'denials',denials,
   'pin',case when pin.task_id is null then null else to_jsonb(pin) end);
end;
$$;
revoke all on function atum.execution_model_options(uuid,uuid,text,uuid,boolean) from public,anon,authenticated,service_role;
grant execute on function atum.execution_model_options(uuid,uuid,text,uuid,boolean) to service_role;

revoke all on function atum_private.valid_pet_chat_turns(jsonb),atum_private.valid_pet_chat_action(jsonb),
  atum_private.pet_chat_owner(uuid),atum_private.pet_chat_owns(uuid,text),atum_private.pet_chat_view(uuid,text),
  atum_private.pet_chat_forget()
  from public,anon,authenticated,service_role;
revoke all on function atum.pet_chat_context(uuid,text),atum.pet_chat_personality_write(uuid,text,text),
  atum.pet_chat_personality_claim(uuid,text,text),
  atum.pet_chat_record(uuid,text,uuid,text,text,jsonb,text),
  atum.pet_chat_turn_begin(uuid,uuid,text),atum.pet_chat_turn_settle(uuid,uuid,text,uuid,bigint)
  from public,anon,authenticated,service_role;
grant execute on function atum.pet_chat_context(uuid,text),atum.pet_chat_personality_write(uuid,text,text),
  atum.pet_chat_personality_claim(uuid,text,text),
  atum.pet_chat_record(uuid,text,uuid,text,text,jsonb,text),
  atum.pet_chat_turn_begin(uuid,uuid,text),atum.pet_chat_turn_settle(uuid,uuid,text,uuid,bigint)
  to service_role;
