-- Personal Friends. Only server RPCs can create a binding or write published content.
begin;
set local lock_timeout = '5s';

create table atum_private.audience_state (
  owner uuid not null references atum.principals(id),
  agent uuid not null references atum.principals(id),
  audience text not null default 'friends' check (audience = 'friends'),
  channel text not null default 'personal_dm' check (channel = 'personal_dm'),
  organization uuid check (organization is null),
  team_channel uuid check (team_channel is null),
  revision bigint not null default 0,
  fence bigint not null default 0,
  enabled boolean not null default false,
  skills text[] not null default array['share','relay','message'],
  daily_cap integer not null default 3 check (daily_cap between 0 and 10),
  primary key (owner,agent,audience,channel)
);
create table atum_private.audience_items (
  owner uuid not null, agent uuid not null, audience text not null, channel text not null,
  id uuid not null default gen_random_uuid(),
  target text not null check (target ~ '^(public_card|friends_context|share:[a-z0-9][a-z0-9_-]{0,39})$'),
  revision bigint not null, title text, value text not null,
  state text not null default 'live' check (state in ('live','paused','retired')),
  primary key (owner,agent,audience,channel,target),
  unique (id),
  foreign key (owner,agent,audience,channel) references atum_private.audience_state on delete cascade
);
create table atum_private.audience_turns (
  owner uuid not null, agent uuid not null, audience text not null, channel text not null,
  id uuid not null default gen_random_uuid(),
  contact uuid not null references atum_private.guest_contacts(id) on delete cascade,
  friend uuid not null references atum.principals(id),
  room text not null, event text not null, sender text not null,
  contact_revision bigint not null, generation bigint not null, fence bigint not null,
  key_hash text not null, input_digest text not null,
  scope jsonb not null, aliases jsonb not null,
  receipt_digest text, created_at timestamptz not null default clock_timestamp(),
  primary key (owner,agent,audience,channel,id),
  unique (id), unique (agent,room,event),
  foreign key (owner,agent,audience,channel) references atum_private.audience_state on delete cascade
);
create index audience_turns_friend on atum_private.audience_turns(friend);
create index audience_turns_contact on atum_private.audience_turns(contact);
create table atum_private.audience_effects (
  owner uuid not null, agent uuid not null, audience text not null, channel text not null,
  turn uuid not null, ordinal integer not null,
  id uuid not null default gen_random_uuid(),
  kind text not null check (kind in ('answer','share','relay','message')),
  body text, item uuid, item_revision bigint,
  reply text, claimed_at timestamptz,
  created_at timestamptz not null default clock_timestamp(),
  expires_at timestamptz not null,
  primary key (owner,agent,audience,channel,turn,ordinal),
  unique (id),
  foreign key (owner,agent,audience,channel,turn) references atum_private.audience_turns on delete cascade
);
create table atum_private.audience_proposals (
  owner uuid not null, agent uuid not null, audience text not null, channel text not null,
  id uuid not null default gen_random_uuid(),
  room text not null, event text not null, generation bigint not null, event_at timestamptz not null,
  base bigint not null, display jsonb not null, display_digest text not null,
  state text not null default 'proposed' check (state in ('proposed','approved','declined')),
  created_at timestamptz not null default clock_timestamp(),
  expires_at timestamptz not null default (clock_timestamp()+interval '24 hours'),
  primary key (owner,agent,audience,channel,id),
  unique (agent,room,event),
  foreign key (owner,agent,audience,channel) references atum_private.audience_state on delete cascade
);
-- Only the outer definer can set this transaction's compile binding. A caller-set GUC
-- or rank cannot select another tenant. The inner reader has no membership or login.
create table atum_private.audience_compile_context (
  backend integer not null, tx xid8 not null,
  owner uuid not null, agent uuid not null, audience text not null, channel text not null,
  primary key (backend,tx),
  foreign key (owner,agent,audience,channel) references atum_private.audience_state on delete cascade
);
alter table atum_private.audience_state enable row level security;
alter table atum_private.audience_items enable row level security;
alter table atum_private.audience_turns enable row level security;
alter table atum_private.audience_effects enable row level security;
alter table atum_private.audience_proposals enable row level security;
alter table atum_private.audience_compile_context enable row level security;
revoke all on atum_private.audience_state,atum_private.audience_items,atum_private.audience_turns,
  atum_private.audience_effects,atum_private.audience_proposals,atum_private.audience_compile_context
from public,anon,authenticated,service_role;

do $$ begin
  if not exists(select from pg_roles where rolname='atum_audience_reader') then
    create role atum_audience_reader nologin noinherit nobypassrls;
  end if;
end $$;
grant usage on schema atum_private to atum_audience_reader;
grant select on atum_private.audience_items,atum_private.audience_compile_context to atum_audience_reader;
create policy audience_compile_context on atum_private.audience_compile_context to atum_audience_reader
using (backend=pg_backend_pid() and tx=pg_current_xact_id_if_assigned());
create policy audience_live_items on atum_private.audience_items to atum_audience_reader
using (state='live' and exists (
  select from atum_private.audience_compile_context c
  where (c.owner,c.agent,c.audience,c.channel)=(audience_items.owner,audience_items.agent,audience_items.audience,audience_items.channel)
));
create function atum_private.audience_live_items() returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
  select coalesce(jsonb_agg(jsonb_build_object('id',id,'target',target,'revision',revision,
    'title',title,'value',value) order by target collate "C"),'[]'::jsonb)
  from atum_private.audience_items
$$;
revoke all on function atum_private.audience_live_items() from public,anon,authenticated,service_role;
-- ALTER OWNER requires CREATE on the containing schema. The reader retains only USAGE.
grant create on schema atum_private to atum_audience_reader;
do $$
declare migration_owner text := current_user; granted_self boolean := false;
begin
  if not pg_has_role(migration_owner,'atum_audience_reader','SET') then
    execute format('grant atum_audience_reader to %I with set true',migration_owner);
    granted_self := true;
  end if;
  alter function atum_private.audience_live_items() owner to atum_audience_reader;
  set local role atum_audience_reader;
  execute format('grant execute on function atum_private.audience_live_items() to %I',migration_owner);
  execute format('set local role %I',migration_owner);
  if granted_self then
    execute format('revoke atum_audience_reader from %I granted by %I',migration_owner,migration_owner);
  end if;
end $$;
revoke create on schema atum_private from atum_audience_reader;

create function atum_private.audience_lock(p_owner uuid,p_agent uuid,p_create boolean default false)
returns atum_private.audience_state language plpgsql set search_path=pg_catalog,pg_temp as $$
declare result atum_private.audience_state;
begin
  if not atum_private.google_main_agent(p_owner,p_agent) then
    raise exception 'audience_denied' using errcode='42501';
  end if;
  if p_create then
    insert into atum_private.audience_state(owner,agent) values (p_owner,p_agent) on conflict do nothing;
  end if;
  select * into result from atum_private.audience_state
  where owner=p_owner and agent=p_agent and audience='friends' and channel='personal_dm' for update;
  return result;
end $$;

create function atum_private.audience_projection(s atum_private.audience_state,p_preview boolean)
returns jsonb language plpgsql set search_path=pg_catalog,pg_temp as $$
declare items jsonb; card text; context text; shares jsonb; aliases jsonb;
begin
  if s.owner is not null then
    insert into atum_private.audience_compile_context values (pg_backend_pid(),pg_current_xact_id(),s.owner,s.agent,s.audience,s.channel);
    items := atum_private.audience_live_items();
    delete from atum_private.audience_compile_context where backend=pg_backend_pid() and tx=pg_current_xact_id();
  end if;
  select i->>'value' into card from jsonb_array_elements(items) i where i->>'target'='public_card';
  select i->>'value' into context from jsonb_array_elements(items) i where i->>'target'='friends_context';
  select coalesce(jsonb_agg(jsonb_build_object('ref','s'||n,'title',i->>'title') ||
      case when p_preview then jsonb_build_object('value',i->>'value') else '{}'::jsonb end order by n),'[]'::jsonb),
    coalesce(jsonb_object_agg('s'||n,jsonb_build_object('id',i->'id','revision',i->'revision')),'{}'::jsonb)
    into shares,aliases
    from (select i,row_number() over(order by ord) n from jsonb_array_elements(items) with ordinality x(i,ord)
          where i->>'target' like 'share:%' and 'share'=any(s.skills)) rows;
  return jsonb_build_object('scope',jsonb_build_object(
    'version','atum.audience-turn/1','audience','friends','scope_revision',coalesce(s.revision,0),
    'scope_fence',coalesce(s.fence,0),'public_card',card,'friends_context',context,'shares',shares,
    'skills',coalesce(to_jsonb(s.skills),'[]'::jsonb)), 'aliases',aliases);
end $$;

-- The strict card schemas use ASCII keys and safe integers. Digest strings use
-- NFC like the protocol helper. Wire byte checks measure the original strings.
create function atum_private.audience_canonical(p_value jsonb,p_nfc boolean default true) returns text
language sql immutable strict set search_path=pg_catalog,pg_temp as $$
select case jsonb_typeof(p_value)
  when 'object' then (select '{'||coalesce(string_agg(to_jsonb(key)::text||':'||
    atum_private.audience_canonical(value,p_nfc),',' order by key collate "C"),'')||'}' from jsonb_each(p_value))
  when 'array' then (select '['||coalesce(string_agg(atum_private.audience_canonical(value,p_nfc),',' order by ord),'')||']'
    from jsonb_array_elements(p_value) with ordinality as a(value,ord))
  when 'string' then case when p_nfc then to_jsonb(normalize(p_value #>> '{}', NFC))::text else p_value::text end
  else p_value::text end
$$;
create function atum_private.audience_digest(p_value jsonb) returns text
language sql immutable strict set search_path=pg_catalog,pg_temp as $$
  select encode(extensions.digest(convert_to(atum_private.audience_canonical(p_value),'UTF8'),'sha256'),'hex')
$$;
create function atum_private.audience_text(p_value jsonb,p_limit integer,p_nfc boolean default true) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select coalesce(jsonb_typeof(p_value)='string' and char_length(case when p_nfc then normalize(p_value #>> '{}',NFC) else p_value #>> '{}' end) between 1 and p_limit
    and (p_value #>> '{}') ~ '[^[:space:]]'
    and translate(p_value #>> '{}',E'\t\n','') !~ '[\x01-\x1F\x7F]',false)
$$;
create function atum_private.audience_keys(p_value jsonb,variadic p_keys text[]) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select case when jsonb_typeof(p_value)='object' then p_value ?& p_keys and p_value-p_keys='{}'::jsonb else false end
$$;

create function atum_private.audience_operations(p_ops jsonb) returns boolean
language plpgsql immutable set search_path=pg_catalog,pg_temp as $$
declare op jsonb;
begin
  if jsonb_typeof(p_ops) is distinct from 'array' or jsonb_array_length(p_ops) not between 1 and 6 then return false; end if;
  for op in select value from jsonb_array_elements(p_ops) loop
    if not coalesce(case op->>'op'
      when 'put_intro' then atum_private.audience_keys(op,'op','target','value')
        and op->>'target' in ('public_card','friends_context')
        and atum_private.audience_text(op->'value',case when op->>'target'='public_card' then 1000 else 2000 end)
      when 'put_share' then atum_private.audience_keys(op,'op','target','title','value')
        and op->>'target' ~ '^share:[a-z0-9][a-z0-9_-]{0,39}$'
        and atum_private.audience_text(op->'title',120) and atum_private.audience_text(op->'value',2000)
      when 'set_enabled' then atum_private.audience_keys(op,'op','enabled') and jsonb_typeof(op->'enabled')='boolean'
      when 'set_skill' then atum_private.audience_keys(op,'op','skill','enabled') and jsonb_typeof(op->'enabled')='boolean'
        and op->>'skill' in ('share','relay','message')
      when 'set_cap' then atum_private.audience_keys(op,'op','cap') and jsonb_typeof(op->'cap')='number'
        and op->>'cap' ~ '^(10|[0-9])$'
      else op->>'op' in ('pause','retire') and atum_private.audience_keys(op,'op','target')
        and op->>'target' ~ '^(public_card|friends_context|share:[a-z0-9][a-z0-9_-]{0,39})$'
    end,false) then return false; end if;
  end loop;
  return (select count(*)=count(distinct coalesce(i->>'target',i->>'skill',i->>'op')) from jsonb_array_elements(p_ops) i);
end $$;

create function atum_private.audience_changes(s atum_private.audience_state,p_ops jsonb) returns jsonb
language sql set search_path=pg_catalog,pg_temp as $$
  select jsonb_agg(jsonb_build_object('operation',o.op,'before',case o.op->>'op'
    when 'set_enabled' then to_jsonb(s.enabled)
    when 'set_skill' then to_jsonb((o.op->>'skill')=any(s.skills))
    when 'set_cap' then to_jsonb(s.daily_cap)
    else (select jsonb_build_object('title',i.title,'value',i.value,'state',i.state)
         from atum_private.audience_items i where (i.owner,i.agent,i.audience,i.channel)=(s.owner,s.agent,s.audience,s.channel)
         and i.target=o.op->>'target') end, 'warnings',to_jsonb(array_remove(array[
      case when t.value ~ '[+]?[0-9][0-9 ().-]{6,}[0-9]' then 'phone' end,
      case when t.value ~* '[[:alnum:]._%+-]+@[[:alnum:].-]+\.[[:alpha:]]{2,}' then 'email' end,
      case when t.value ~* '(https?://|www\.)[^[:space:]]+' then 'link' end
    ],null))) order by o.ord)
  from jsonb_array_elements(p_ops) with ordinality o(op,ord)
  cross join lateral (select concat_ws(' ',o.op->>'title',o.op->>'value') value) t
$$;

create function atum_private.audience_apply(s atum_private.audience_state,p_ops jsonb) returns void
language plpgsql set search_path=pg_catalog,pg_temp as $$
declare op jsonb; projected jsonb;
begin
  for op in select value from jsonb_array_elements(p_ops) loop
    case op->>'op'
      when 'put_intro','put_share' then
        insert into atum_private.audience_items(owner,agent,audience,channel,target,revision,title,value)
        values(s.owner,s.agent,s.audience,s.channel,op->>'target',s.revision+1,op->>'title',op->>'value')
        on conflict(owner,agent,audience,channel,target) do update
        set revision=excluded.revision,title=excluded.title,value=excluded.value,state='live';
      when 'pause','retire' then
        update atum_private.audience_items set revision=s.revision+1,
          state=case when op->>'op'='pause' then 'paused' else 'retired' end
        where (owner,agent,audience,channel)=(s.owner,s.agent,s.audience,s.channel) and target=op->>'target'
          and state<>'retired';
        if not found then raise exception 'audience_stale' using errcode='PT409'; end if;
      when 'set_enabled' then s.enabled := (op->>'enabled')::boolean;
      when 'set_cap' then s.daily_cap := (op->>'cap')::integer;
      when 'set_skill' then
        s.skills := array_remove(s.skills,op->>'skill');
        if (op->>'enabled')::boolean then s.skills := array_append(s.skills,op->>'skill'); end if;
    end case;
  end loop;
  if (select count(*) from atum_private.audience_items i
      where (i.owner,i.agent,i.audience,i.channel)=(s.owner,s.agent,s.audience,s.channel) and i.target like 'share:%' and i.state<>'retired') > 8 then
    raise exception 'audience_item_limit' using errcode='PT409';
  end if;
  projected := atum_private.audience_projection(s,false)->'scope';
  if octet_length(atum_private.audience_canonical(projected))>13900 then
    raise exception 'audience_scope_limit' using errcode='PT409';
  end if;
  -- Every edit invalidates the old compiled transcript, including replacements.
  update atum_private.audience_state set enabled=s.enabled,skills=s.skills,daily_cap=s.daily_cap,
    revision=s.revision+1,fence=s.fence+1
    where (owner,agent,audience,channel)=(s.owner,s.agent,s.audience,s.channel);
end $$;

-- Existing Contacts/Guest authority remains the source of friend admission and spend.
-- Locks taken here survive through completion or dispatch authorization.
create function atum_private.audience_contact(
  p_owner uuid,p_agent uuid,p_room text,p_sender text,p_event text,p_generation bigint,p_key text,p_completed boolean
) returns jsonb language plpgsql set search_path=pg_catalog,pg_temp as $$
declare c atum_private.guest_contacts; friend_id uuid; meter jsonb; ceiling bigint;
begin
  perform pg_advisory_xact_lock_shared(hashtextextended('cloud-authority-owner:'||p_owner::text,159));
  perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
  select * into c from atum_private.guest_contacts where owner=p_owner and agent=p_agent
    and room=p_room and mxid=p_sender and enabled for share;
  if not found then return null; end if;
  select h.principal into friend_id from atum_private.human_matrix_users h
    join atum.principals p on p.id=h.principal
    where h.matrix_user=c.mxid and p.kind='human' and p.state='active' and p.id<>p_owner for share of p;
  if not found then return null; end if;
  perform from atum_private.agent_runtime where owner=p_owner and agent=p_agent and runtime='hermes'
    and generation=p_generation and state='active' and desired='running' for share;
  if not found then return null; end if;
  if exists(select from atum_private.cloud_turn_stops
    where owner=p_owner and agent=p_agent and room=c.room and event=p_event) then return null; end if;
  ceiling := atum.guest_usage_ceiling(p_owner,p_agent,c.id,p_key);
  select state into meter from atum_private.hermes_usage_keys where key_hash=p_key and payer=p_owner and agent=p_agent
    and audience_type='guest' and audience_scope_id=c.id for share;
  if ceiling is null or meter is null or coalesce((meter->>'final')::boolean,false)
    or (case when p_completed then
      coalesce(meter->>'disable_reason','wallet_empty')<>'wallet_empty'
      or (coalesce((meter->>'provider_disabled')::boolean,false) and meter->>'disable_reason' is distinct from 'wallet_empty')
    else meter->>'disable_reason' is not null or coalesce((meter->>'provider_disabled')::boolean,false)
      or coalesce((meter->>'sent_disabled')::boolean,false)
      or coalesce((meter->>'applied_limit')::bigint,0) not between 1 and ceiling
      or coalesce((meter->>'settled')::bigint,0)>=least(ceiling,(meter->>'applied_limit')::bigint)
      or (meter->>'sent_limit' is not null and (meter->>'sent_limit')::bigint not between 1 and ceiling) end)
  then return null; end if;
  return jsonb_build_object('id',c.id,'revision',c.revision,'friend',friend_id);
end $$;

create function atum.audience_scope_compile(
  p_owner uuid,p_agent uuid,p_room text,p_event text,p_sender text,p_assistant text,p_generation bigint,p_key text,p_input_digest text
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare s atum_private.audience_state; t atum_private.audience_turns; bound jsonb; compiled jsonb;
begin
  if p_input_digest is null or p_input_digest !~ '^[a-f0-9]{64}$' or not exists (
    select from atum.matrix_agents where owner=p_owner and principal=p_agent and matrix_user=p_assistant
  ) then return null; end if;
  select * into t from atum_private.audience_turns where owner=p_owner and agent=p_agent
    and audience='friends' and channel='personal_dm' and room=p_room and event=p_event;
  bound := atum_private.audience_contact(p_owner,p_agent,p_room,p_sender,p_event,p_generation,p_key,t.receipt_digest is not null);
  s := atum_private.audience_lock(p_owner,p_agent);
  if t.id is null and (s.owner is null or not s.enabled) then return null; end if;
  if bound is null or s.owner is null or not s.enabled then return jsonb_build_object('denied',true); end if;
  if t.id is null then
    -- No conversion of a legacy turn already dispatched or completed.
    perform from atum_private.guest_events where agent=p_agent and room=p_room and event=p_event
      and contact=(bound->>'id')::uuid and revision=(bound->>'revision')::bigint and state='reserved' for update;
    if not found then return jsonb_build_object('denied',true); end if;
    compiled := atum_private.audience_projection(s,false);
    insert into atum_private.audience_turns(owner,agent,audience,channel,contact,friend,room,event,sender,
      contact_revision,generation,fence,key_hash,input_digest,scope,aliases)
    values(s.owner,s.agent,s.audience,s.channel,(bound->>'id')::uuid,(bound->>'friend')::uuid,p_room,p_event,p_sender,
      (bound->>'revision')::bigint,p_generation,s.fence,p_key,p_input_digest,compiled->'scope',compiled->'aliases')
    on conflict(agent,room,event) do nothing;
    select * into t from atum_private.audience_turns where (owner,agent,audience,channel)=(s.owner,s.agent,s.audience,s.channel)
      and room=p_room and event=p_event;
  end if;
  if t.id is null or t.contact::text<>bound->>'id' or t.contact_revision<>(bound->>'revision')::bigint
    or t.friend::text<>bound->>'friend' or t.generation<>p_generation or t.sender<>p_sender
    or t.fence<>s.fence or t.key_hash<>p_key or t.input_digest<>p_input_digest then
    return jsonb_build_object('denied',true);
  end if;
  return jsonb_build_object('turn',t.id,'scope',t.scope,'input_digest',t.input_digest,'completed',t.receipt_digest is not null);
end $$;

-- All effectful entry points load the tuple by the persisted reservation and recheck
-- the contact, runtime, billing and policy locks. The caller supplies no ring or rank.
create function atum_private.audience_current(
  p_owner uuid,p_agent uuid,p_turn uuid,p_generation bigint,p_input_digest text,p_completed boolean
) returns atum_private.audience_turns language plpgsql set search_path=pg_catalog,pg_temp as $$
declare t atum_private.audience_turns; s atum_private.audience_state; bound jsonb;
begin
  select * into t from atum_private.audience_turns where id=p_turn and owner=p_owner and agent=p_agent
    and audience='friends' and channel='personal_dm';
  if not found or t.generation is distinct from p_generation or t.input_digest is distinct from p_input_digest
    then return null; end if;
  bound := atum_private.audience_contact(t.owner,t.agent,t.room,t.sender,t.event,t.generation,t.key_hash,
    p_completed or t.receipt_digest is not null);
  if bound is null or t.contact::text<>bound->>'id' or t.contact_revision<>(bound->>'revision')::bigint
    or t.friend::text<>bound->>'friend' then return null; end if;
  s := atum_private.audience_lock(t.owner,t.agent);
  if s.owner is null or not s.enabled or t.fence<>s.fence then return null; end if;
  -- Read the receipt again after waiting for the authority lock.
  select * into t from atum_private.audience_turns where id=p_turn and (owner,agent,audience,channel)=(s.owner,s.agent,s.audience,s.channel);
  return t;
end $$;

create function atum.audience_turn_check(p_owner uuid,p_agent uuid,p_turn uuid,p_generation bigint,p_input_digest text)
returns boolean language sql security definer set search_path=pg_catalog,pg_temp as $$
  select (atum_private.audience_current(p_owner,p_agent,p_turn,p_generation,p_input_digest,false)).id is not null
$$;

create function atum_private.audience_receipt_valid(p_receipt jsonb) returns boolean
language plpgsql immutable set search_path=pg_catalog,pg_temp as $$
declare ops jsonb := p_receipt->'intents'; op jsonb;
begin
  if not atum_private.audience_keys(p_receipt,'version','turn','input_digest','scope_fence','answer','intents')
    or p_receipt->>'version' is distinct from 'atum.audience-turn/1'
    or not atum_private.audience_text(p_receipt->'answer',2000,false)
    or jsonb_typeof(p_receipt->'scope_fence') is distinct from 'number'
    or coalesce(p_receipt->>'scope_fence','') !~ '^(0|[1-9][0-9]{0,15})$'
    or jsonb_typeof(ops) is distinct from 'array' or jsonb_array_length(ops)>2
    or octet_length(atum_private.audience_canonical(ops,false))>2048
    or octet_length(atum_private.audience_canonical(p_receipt,false))>8192 then return false; end if;
  for op in select value from jsonb_array_elements(ops) loop
    if not coalesce(case op->>'kind'
      when 'share' then atum_private.audience_keys(op,'kind','ref') and op->>'ref' ~ '^s[1-8]$' and jsonb_array_length(ops)=1
      when 'relay' then atum_private.audience_keys(op,'kind','question') and atum_private.audience_text(op->'question',300,false)
      when 'message' then atum_private.audience_keys(op,'kind','text') and atum_private.audience_text(op->'text',500,false)
      else false end,false) then return false; end if;
  end loop;
  return (select count(*)=count(distinct i->>'kind') from jsonb_array_elements(ops) i);
end $$;

create function atum.audience_turn_complete(
  p_owner uuid,p_agent uuid,p_turn uuid,p_generation bigint,p_input_digest text,p_receipt jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare t atum_private.audience_turns; s atum_private.audience_state; receipt_hash text;
  op jsonb; pin jsonb; item_row atum_private.audience_items; notice text := ''; n integer := 0; used integer;
begin
  if not atum_private.audience_receipt_valid(p_receipt)
    or p_receipt->>'turn' is distinct from p_turn::text or p_receipt->>'input_digest' is distinct from p_input_digest then
    raise exception 'audience_receipt_invalid' using errcode='22023';
  end if;
  t := atum_private.audience_current(p_owner,p_agent,p_turn,p_generation,p_input_digest,false);
  if t.id is null or t.fence::text is distinct from p_receipt->>'scope_fence' then
    raise exception 'audience_stale' using errcode='PT409';
  end if;
  receipt_hash := encode(extensions.digest(convert_to(atum_private.audience_canonical(p_receipt,false),'UTF8'),'sha256'),'hex');
  if t.receipt_digest is not null then
    if t.receipt_digest<>receipt_hash then raise exception 'audience_stale' using errcode='PT409'; end if;
    return jsonb_build_object('state','completed');
  end if;
  perform from atum_private.guest_events where agent=t.agent and room=t.room and event=t.event
    and contact=t.contact and revision=t.contact_revision and state='running' and lease_until>clock_timestamp() for update;
  if not found then raise exception 'audience_stale' using errcode='PT409'; end if;
  select * into s from atum_private.audience_state where (owner,agent,audience,channel)=(t.owner,t.agent,t.audience,t.channel);
  select count(*) into used from atum_private.audience_effects e join atum_private.audience_turns tr
    on (tr.owner,tr.agent,tr.audience,tr.channel,tr.id)=(e.owner,e.agent,e.audience,e.channel,e.turn)
    where (tr.owner,tr.agent,tr.audience,tr.channel)=(t.owner,t.agent,t.audience,t.channel) and tr.contact=t.contact
      and e.kind<>'answer' and e.created_at >= date_trunc('day',clock_timestamp(),'UTC');
  if jsonb_array_length(p_receipt->'intents')>0 and used+jsonb_array_length(p_receipt->'intents')>s.daily_cap then
    raise exception 'audience_cap' using errcode='PT429';
  end if;
  for op in select value from jsonb_array_elements(p_receipt->'intents') loop
    n := n+1;
    if not (op->>'kind'=any(s.skills)) then raise exception 'audience_stale' using errcode='PT409'; end if;
    if op->>'kind'='share' then
      pin := t.aliases->(op->>'ref');
      select * into item_row from atum_private.audience_items where (owner,agent,audience,channel)=(t.owner,t.agent,t.audience,t.channel)
        and id=(pin->>'id')::uuid and revision=(pin->>'revision')::bigint and state='live';
      if not found then raise exception 'audience_stale' using errcode='PT409'; end if;
    else
      notice := notice || case op->>'kind' when 'relay' then E'\nI’ve asked the owner.' else E'\nI’ve passed your message to the owner.' end;
    end if;
    insert into atum_private.audience_effects(owner,agent,audience,channel,turn,ordinal,kind,body,item,item_revision,expires_at)
      values(t.owner,t.agent,t.audience,t.channel,t.id,n,op->>'kind',coalesce(op->>'question',op->>'text'),item_row.id,item_row.revision,
        clock_timestamp()+case op->>'kind' when 'relay' then interval '72 hours' when 'message' then interval '14 days' else interval '15 minutes' end);
  end loop;
  if item_row.id is null then
    insert into atum_private.audience_effects(owner,agent,audience,channel,turn,ordinal,kind,body,expires_at)
      values(t.owner,t.agent,t.audience,t.channel,t.id,0,'answer',(p_receipt->>'answer')||notice,clock_timestamp()+interval '15 minutes');
  end if;
  update atum_private.audience_turns set receipt_digest=receipt_hash
    where (owner,agent,audience,channel,id)=(t.owner,t.agent,t.audience,t.channel,t.id);
  -- Never store a scoped answer in the older host's replay/publication path.
  update atum_private.guest_events set state='completed',lease_until=null
    where agent=t.agent and room=t.room and event=t.event and contact=t.contact and revision=t.contact_revision;
  return jsonb_build_object('state','completed');
end $$;

create function atum.audience_delivery_list(p_owner uuid,p_agent uuid,p_turn uuid,p_generation bigint,p_input_digest text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare t atum_private.audience_turns;
begin
  t := atum_private.audience_current(p_owner,p_agent,p_turn,p_generation,p_input_digest,true);
  if t.id is null or t.receipt_digest is null then return '[]'::jsonb; end if;
  return (select coalesce(jsonb_agg(e.id order by e.ordinal),'[]'::jsonb) from atum_private.audience_effects e
    where (e.owner,e.agent,e.audience,e.channel,e.turn)=(t.owner,t.agent,t.audience,t.channel,t.id)
    and e.claimed_at is null and e.expires_at>clock_timestamp() and (e.kind in ('share','answer') or e.reply is not null));
end $$;

-- The committing claim is the irrevocable dispatch authorization. No prior RPC
-- releases the body or recipient. An unknown external outcome is not reissued.
create function atum.audience_delivery_claim(
  p_owner uuid,p_agent uuid,p_turn uuid,p_generation bigint,p_input_digest text,p_delivery uuid
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare t atum_private.audience_turns; e atum_private.audience_effects; message text;
begin
  t := atum_private.audience_current(p_owner,p_agent,p_turn,p_generation,p_input_digest,true);
  if t.id is null or t.receipt_digest is null then return null; end if;
  select * into e from atum_private.audience_effects where (owner,agent,audience,channel,turn)=(t.owner,t.agent,t.audience,t.channel,t.id)
    and id=p_delivery and claimed_at is null and expires_at>clock_timestamp();
  if not found then return null; end if;
  case e.kind
    when 'answer' then message := e.body;
    when 'share' then
      select value into message from atum_private.audience_items where (owner,agent,audience,channel)=(t.owner,t.agent,t.audience,t.channel)
        and id=e.item and revision=e.item_revision and state='live';
    else
      if e.reply is not null then message := 'The owner replies: '||e.reply; end if;
  end case;
  if message is null then return null; end if;
  update atum_private.audience_effects set claimed_at=clock_timestamp()
    where (owner,agent,audience,channel,turn,ordinal)=(e.owner,e.agent,e.audience,e.channel,e.turn,e.ordinal);
  return jsonb_build_object('version','atum.audience-turn/1','deliveryId',e.id,
    'kind',case when e.reply is not null then 'reply' else e.kind end,
    'room',t.room,'recipient',t.sender,'sourceEvent',t.event,'body',message);
end $$;

create function atum.audience_turn_running(p_owner uuid,p_agent uuid,p_turn uuid,p_generation bigint,p_input_digest text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare t atum_private.audience_turns;
begin
  t := atum_private.audience_current(p_owner,p_agent,p_turn,p_generation,p_input_digest,false);
  if t.id is null then raise exception 'audience_stale' using errcode='PT409'; end if;
  if t.receipt_digest is not null then return jsonb_build_object('state','completed'); end if;
  update atum_private.guest_events set state='running',lease_until=clock_timestamp()+interval '150 seconds'
  where agent=t.agent and room=t.room and event=t.event and contact=t.contact and revision=t.contact_revision
    and (state='reserved' or (state='running' and lease_until<=clock_timestamp()));
  if not found then raise exception 'audience_turn_running' using errcode='PT409'; end if;
  return jsonb_build_object('state','running');
end $$;

-- The same event can be replayed by an older host or after a flag change. Never
-- let the legacy update path attach its unversioned publication to a scoped turn.
create function atum_private.audience_guest_event_backstop() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if (new.result is not null or new.publication is not null or new.state='delivered')
    and exists(select from atum_private.audience_turns t
      where t.agent=old.agent and t.room=old.room and t.event=old.event and t.contact=old.contact) then
    raise exception 'audience_receipt_required' using errcode='PT409';
  end if;
  return new;
end $$;
create trigger audience_guest_event_backstop before update on atum_private.guest_events
for each row execute function atum_private.audience_guest_event_backstop();

create function atum.audience_reply_pending(p_owner uuid,p_agent uuid,p_generation bigint)
returns jsonb language sql security definer set search_path=pg_catalog,pg_temp as $$
  select coalesce(jsonb_agg(to_jsonb(p)),'[]'::jsonb) from (
    select t.id as turn,t.room,t.event,t.sender
    from atum_private.audience_turns t join atum_private.audience_state s using(owner,agent,audience,channel)
    join atum_private.guest_contacts c on c.id=t.contact and c.revision=t.contact_revision and c.enabled
    where t.owner=p_owner and t.agent=p_agent and t.audience='friends' and t.channel='personal_dm'
    and t.generation=p_generation and t.fence=s.fence and s.enabled and exists (
      select from atum_private.audience_effects e where (e.owner,e.agent,e.audience,e.channel,e.turn)=(t.owner,t.agent,t.audience,t.channel,t.id)
        and e.reply is not null and e.claimed_at is null and e.expires_at>clock_timestamp())
    order by t.created_at,t.id limit 30
  ) p
$$;

create function atum.audience_owner_view(p_owner uuid,p_agent uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare s atum_private.audience_state;
begin
  s := atum_private.audience_lock(p_owner,p_agent);
  return jsonb_build_object('revision',coalesce(s.revision,0),'enabled',coalesce(s.enabled,false),
    'skills',coalesce(s.skills,array['share','relay','message']),'dailyCap',coalesce(s.daily_cap,3),
    'items',(select coalesce(jsonb_agg(jsonb_build_object('id',id,'target',target,'revision',revision,
      'title',title,'value',value,'state',state) order by target),'[]'::jsonb) from atum_private.audience_items
      where (owner,agent,audience,channel)=(s.owner,s.agent,s.audience,s.channel)));
end $$;
create function atum.audience_owner_preview(p_owner uuid,p_agent uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare s atum_private.audience_state; scope jsonb;
begin
  s := atum_private.audience_lock(p_owner,p_agent);
  scope := atum_private.audience_projection(s,true)->'scope';
  return jsonb_build_object('enabled',coalesce(s.enabled,false),'audience','friends','revision',coalesce(s.revision,0),
    'answer',coalesce(nullif(concat_ws(E'\n\n',scope->>'public_card',scope->>'friends_context'),''),'No introduction has been published.'),
    'shares',scope->'shares','skills',scope->'skills');
end $$;
create function atum.audience_owner_edit(p_owner uuid,p_agent uuid,p_base bigint,p_operations jsonb,p_preview boolean default false)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare s atum_private.audience_state; changes jsonb;
begin
  if not atum_private.audience_operations(p_operations) then raise exception 'audience_invalid' using errcode='22023'; end if;
  p_operations := atum_private.audience_canonical(p_operations)::jsonb;
  perform pg_advisory_xact_lock_shared(hashtextextended('cloud-authority-owner:'||p_owner::text,159));
  perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
  s := atum_private.audience_lock(p_owner,p_agent,p_preview is not true);
  if s.owner is null then
    s.owner:=p_owner; s.agent:=p_agent; s.audience:='friends'; s.channel:='personal_dm';
    s.revision:=0; s.enabled:=false; s.skills:=array['share','relay','message']; s.daily_cap:=3;
  end if;
  if p_base is distinct from s.revision then raise exception 'audience_stale' using errcode='PT409'; end if;
  changes := atum_private.audience_changes(s,p_operations);
  if p_preview then return jsonb_build_object('revision',s.revision,'changes',changes); end if;
  perform atum_private.audience_apply(s,p_operations);
  return jsonb_build_object('revision',s.revision+1,'changes',changes);
end $$;

create function atum_private.audience_proposal_authorized(p_owner uuid,p_agent uuid,p_room text,p_event text,
  p_generation bigint,p_event_at timestamptz) returns boolean
language plpgsql set search_path=pg_catalog,pg_temp as $$
declare facts jsonb;
begin
  -- The answering lock is also used by the persistent Google latch and runtime moves.
  facts := atum.google_mcp_owner_facts(p_owner,p_agent);
  return facts is not null and facts->>'room' is not distinct from p_room
    and (facts->>'generation')::bigint is not distinct from p_generation
    and p_event_at>=to_timestamp((facts->>'runtimeUpdatedAt')::double precision/1000)
    and not exists(select from atum_private.google_agent_latches where owner=p_owner and agent=p_agent)
    and not exists(select from atum_private.agent_runtime_google_fences where owner=p_owner and agent=p_agent and latched)
    and not exists(select from atum_private.cloud_turn_stops
      where owner=p_owner and agent=p_agent and room=p_room and (event=p_event or requested_at>=p_event_at));
end $$;
create function atum_private.audience_card(p atum_private.audience_proposals)
returns jsonb language sql set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('proposalId',p.id,'digest',p.display_digest,'display',p.display,'expiresAt',p.expires_at)
$$;

create function atum.audience_proposal_create(p_owner uuid,p_agent uuid,p_room text,p_event text,p_generation bigint,
  p_event_ms bigint,p_operations jsonb,p_selected jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare s atum_private.audience_state; p atum_private.audience_proposals; chosen jsonb; display jsonb;
  event_at timestamptz; ix jsonb; previous integer := -1;
begin
  if not atum_private.audience_operations(p_operations) or jsonb_typeof(p_selected) is distinct from 'array'
    or jsonb_array_length(p_selected) not between 1 and 6 or p_event_ms is null
    or p_event_ms not between 0 and 9999999999999 then raise exception 'audience_invalid' using errcode='22023'; end if;
  p_operations := atum_private.audience_canonical(p_operations)::jsonb;
  for ix in select value from jsonb_array_elements(p_selected) loop
    if ix::text !~ '^[0-5]$' or ix::text::integer<=previous or ix::text::integer>=jsonb_array_length(p_operations) then
      raise exception 'audience_invalid' using errcode='22023';
    end if;
    previous := ix::text::integer;
  end loop;
  select jsonb_agg(p_operations->(x.i::text::integer) order by x.n) into chosen
    from jsonb_array_elements(p_selected) with ordinality x(i,n);
  -- Conversational S1a edits only update the two reviewed intro slots. Shares,
  -- controls and publication of other content stay on the direct human route.
  if exists(select from jsonb_array_elements(p_operations) i where i->>'op'<>'put_intro') then
    raise exception 'audience_owner_turn_required' using errcode='42501';
  end if;
  event_at := to_timestamp(p_event_ms::double precision/1000);
  perform pg_advisory_xact_lock_shared(hashtextextended('cloud-authority-owner:'||p_owner::text,159));
  perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
  s := atum_private.audience_lock(p_owner,p_agent,true);
  if event_at not between clock_timestamp()-interval '3 minutes' and clock_timestamp()+interval '5 seconds'
    or p_event !~ '^\$[^[:space:]]+$' or not atum_private.audience_proposal_authorized(p_owner,p_agent,p_room,p_event,p_generation,event_at) then
    raise exception 'audience_owner_turn_required' using errcode='42501';
  end if;
  if exists(select from atum_private.audience_proposals where (owner,agent,audience,channel)=(s.owner,s.agent,s.audience,s.channel)
    and room=p_room and event=p_event) then raise exception 'audience_stale' using errcode='PT409'; end if;
  if (select count(*) from atum_private.audience_proposals
     where (owner,agent,audience,channel)=(s.owner,s.agent,s.audience,s.channel)
       and state='proposed' and expires_at>clock_timestamp())>=3
    or (select count(*) from atum_private.audience_proposals
     where (owner,agent,audience,channel)=(s.owner,s.agent,s.audience,s.channel)
       and created_at>=clock_timestamp()-interval '24 hours')>=10 then
    raise exception 'audience_proposal_cap' using errcode='PT429';
  end if;
  display := jsonb_build_object(
    'binding',jsonb_build_object('owner',s.owner,'agent',s.agent,'audience',s.audience,'channel',s.channel),
    'subject',jsonb_build_object('room',p_room,'event',p_event,'generation',p_generation),
    'base',s.revision,'operations',p_operations,'selected',p_selected,'changes',atum_private.audience_changes(s,chosen));
  insert into atum_private.audience_proposals(owner,agent,audience,channel,room,event,generation,event_at,base,display,display_digest)
    values(s.owner,s.agent,s.audience,s.channel,p_room,p_event,p_generation,event_at,s.revision,display,atum_private.audience_digest(display))
    returning * into p;
  return jsonb_build_object('proposalId',p.id,'confirmationRequired',true);
end $$;
create function atum.audience_proposal_cards(p_owner uuid,p_agent uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare s atum_private.audience_state;
begin
  s := atum_private.audience_lock(p_owner,p_agent);
  return (select coalesce(jsonb_agg(atum_private.audience_card(p) order by p.created_at,p.id),'[]'::jsonb)
    from atum_private.audience_proposals p where (p.owner,p.agent,p.audience,p.channel)=(s.owner,s.agent,s.audience,s.channel)
    and p.state='proposed' and p.expires_at>clock_timestamp());
end $$;
create function atum.audience_proposal_decide(p_owner uuid,p_agent uuid,p_proposal uuid,p_digest text,p_approve boolean)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare s atum_private.audience_state; p atum_private.audience_proposals; chosen jsonb;
begin
  perform pg_advisory_xact_lock_shared(hashtextextended('cloud-authority-owner:'||p_owner::text,159));
  perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
  s := atum_private.audience_lock(p_owner,p_agent);
  select * into p from atum_private.audience_proposals
    where (owner,agent,audience,channel)=(s.owner,s.agent,s.audience,s.channel) and id=p_proposal;
  if p.id is null or p.state<>'proposed' or p.expires_at<=clock_timestamp() then
    raise exception 'audience_stale' using errcode='PT409';
  end if;
  if p.display_digest is distinct from p_digest or p.display_digest<>atum_private.audience_digest(p.display) then
    raise exception 'audience_stale' using errcode='PT409';
  end if;
  if p_approve then
    if p.base<>s.revision or not atum_private.audience_proposal_authorized(p.owner,p.agent,p.room,p.event,p.generation,p.event_at)
      then raise exception 'audience_stale' using errcode='PT409'; end if;
    select jsonb_agg(p.display->'operations'->(x.i::text::integer) order by x.n) into chosen
      from jsonb_array_elements(p.display->'selected') with ordinality x(i,n);
    if p.display->'changes' is distinct from atum_private.audience_changes(s,chosen) then
      raise exception 'audience_stale' using errcode='PT409';
    end if;
    perform atum_private.audience_apply(s,chosen);
  end if;
  update atum_private.audience_proposals set state=case when p_approve then 'approved' else 'declined' end
    where (owner,agent,audience,channel,id)=(p.owner,p.agent,p.audience,p.channel,p.id) returning * into p;
  return jsonb_build_object('proposalId',p.id,'status',p.state);
end $$;

create function atum_private.audience_request_card(e atum_private.audience_effects,t atum_private.audience_turns)
returns jsonb language sql set search_path=pg_catalog,pg_temp as $$
  select card || jsonb_build_object('digest',atum_private.audience_digest(card ||
    jsonb_build_object('owner',t.owner,'agent',t.agent,'audience',t.audience,'channel',t.channel,'sourceEvent',t.event,
      'scopeFence',t.fence,'contactRevision',t.contact_revision,'generation',t.generation)))
  from (select jsonb_build_object('requestId',e.id,'kind',e.kind,'room',t.room,'recipient',t.sender,'text',e.body,
    'replies',case when e.kind='relay' then '["Yes","No","Please ask me later"]'::jsonb else '[]'::jsonb end,
    'status',case when e.reply is null then 'open' else 'answered' end,'expiresAt',e.expires_at) card) v
$$;
create function atum.audience_request_cards(p_owner uuid,p_agent uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare s atum_private.audience_state;
begin
  s := atum_private.audience_lock(p_owner,p_agent);
  return (select coalesce(jsonb_agg(card), '[]'::jsonb) from (
    select atum_private.audience_request_card(e,t) card
    from atum_private.audience_effects e join atum_private.audience_turns t
      on (t.owner,t.agent,t.audience,t.channel,t.id)=(e.owner,e.agent,e.audience,e.channel,e.turn)
    where (e.owner,e.agent,e.audience,e.channel)=(s.owner,s.agent,s.audience,s.channel)
      and e.kind in ('relay','message') and e.expires_at>clock_timestamp()
    order by e.created_at desc,e.id limit 100) cards);
end $$;

create function atum.audience_request_reply(p_owner uuid,p_agent uuid,p_request uuid,p_digest text,p_reply jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.audience_effects; t atum_private.audience_turns; reply_body text;
begin
  select * into e from atum_private.audience_effects where owner=p_owner and agent=p_agent and audience='friends'
    and channel='personal_dm' and id=p_request and kind in ('relay','message');
  select * into t from atum_private.audience_turns where (owner,agent,audience,channel,id)=(e.owner,e.agent,e.audience,e.channel,e.turn);
  t := atum_private.audience_current(p_owner,p_agent,t.id,t.generation,t.input_digest,true);
  if t.id is null then raise exception 'audience_stale' using errcode='PT409'; end if;
  select * into e from atum_private.audience_effects where (owner,agent,audience,channel,turn,id)=(t.owner,t.agent,t.audience,t.channel,t.id,p_request);
  if e.id is null or e.reply is not null or e.expires_at<=clock_timestamp()
    or atum_private.audience_request_card(e,t)->>'digest' is distinct from p_digest then
    raise exception 'audience_stale' using errcode='PT409';
  end if;
  if atum_private.audience_keys(p_reply,'choice') and e.kind='relay'
    and p_reply->>'choice' in ('Yes','No','Please ask me later') then reply_body:=p_reply->>'choice';
  elsif atum_private.audience_keys(p_reply,'text') and atum_private.audience_text(p_reply->'text',500)
    then reply_body:=normalize(p_reply->>'text',NFC);
  else raise exception 'audience_invalid' using errcode='22023'; end if;
  update atum_private.audience_effects set reply=reply_body
    where (owner,agent,audience,channel,turn,ordinal)=(e.owner,e.agent,e.audience,e.channel,e.turn,e.ordinal);
  return jsonb_build_object('requestId',e.id,'status','queued');
end $$;

-- Default MCP read is a metadata projection. There is no tool to fetch request
-- payloads or owner-entered values, and even a model-supplied title is omitted.
create function atum.audience_agent_read(p_owner uuid,p_agent uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare s atum_private.audience_state;
begin
  s := atum_private.audience_lock(p_owner,p_agent);
  return jsonb_build_object('enabled',coalesce(s.enabled,false),'revision',coalesce(s.revision,0),
    'items',(select coalesce(jsonb_agg(jsonb_build_object('id',id,'category',case when target like 'share:%' then 'share'
       else target end) order by id),'[]'::jsonb) from atum_private.audience_items
       where (owner,agent,audience,channel)=(s.owner,s.agent,s.audience,s.channel) and state='live'),
    'requests',(select jsonb_build_object('relay',count(*) filter(where kind='relay'),'message',count(*) filter(where kind='message'))
       from atum_private.audience_effects where (owner,agent,audience,channel)=(s.owner,s.agent,s.audience,s.channel)
       and reply is null and expires_at>clock_timestamp()));
end $$;

create function atum_private.audience_erase_principal(p_principal uuid) returns void
language plpgsql set search_path=pg_catalog,pg_temp as $$
begin
  delete from atum_private.audience_turns where friend=p_principal;
  delete from atum_private.audience_state where owner=p_principal or agent=p_principal;
  delete from atum.rate_limits where bucket like 'audience-mcp:'||p_principal::text||':%';
end $$;

-- Add the S1a erasure while keeping 0573, 0605 and 0610's deployed history immutable.
do $$
declare body text; marker text := 'delete from atum_private.guest_contacts where owner=p;';
begin
  body:=pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure);
  if length(body)-length(replace(body,marker,''))<>length(marker) then
    raise exception '0612 account deletion erasure predecessor drift';
  end if;
  execute replace(body,marker,'perform atum_private.audience_erase_principal(p);'||E'\n '||marker);
end $$;

-- The private helpers and source-data tables have no application grants. Billing
-- gets the runtime seam only. Service-role gets the human/agent Shell RPCs.
do $$
declare f record; gateway_names text[] := array[
  'audience_scope_compile','audience_turn_check','audience_turn_running','audience_turn_complete',
  'audience_delivery_list','audience_delivery_claim','audience_reply_pending'];
begin
  for f in select p.oid::regprocedure signature,p.proname,n.nspname from pg_proc p
    join pg_namespace n on n.oid=p.pronamespace
    where n.nspname in ('atum','atum_private') and starts_with(p.proname,'audience_') and p.proname<>'audience_live_items'
  loop
    execute format('revoke all on function %s from public,anon,authenticated,service_role',f.signature);
    if f.nspname='atum' then
      if f.proname=any(gateway_names) then
        if exists(select from pg_roles where rolname='atum_gateway_billing') then
          execute format('grant execute on function %s to atum_gateway_billing',f.signature);
        end if;
      else
        execute format('grant execute on function %s to service_role',f.signature);
      end if;
    end if;
  end loop;
end $$;
notify pgrst,'reload schema';
commit;
