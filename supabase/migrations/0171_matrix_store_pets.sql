-- Matrix Store pets: existing preference/content custody, external Store paid
-- proofs, creation-only visit eligibility and bounded catalog subsidy. No wallet.
begin;

alter table atum_private.account_pet_blobs drop constraint account_pet_blobs_pkey;
alter table atum_private.account_pet_blobs alter column account_id drop not null;
alter table atum_private.account_pet_blobs add column owner_principal uuid references atum.principals(id) on delete cascade,
  add column confirmed boolean not null default true,
  add constraint account_pet_blobs_owner check(num_nonnulls(account_id,owner_principal)=1),
  add constraint account_pet_blobs_legacy_key unique(account_id,sha256),
  add constraint account_pet_blobs_matrix_key unique(owner_principal,sha256);
alter table atum_private.account_pets alter column account_id drop not null;
alter table atum_private.account_pets add column owner_principal uuid references atum.principals(id) on delete cascade,
  add constraint account_pets_owner check(num_nonnulls(account_id,owner_principal)=1);
create index account_pets_principal on atum_private.account_pets(owner_principal,updated_at desc);

create table atum_private.matrix_pet_visits (
  owner uuid primary key references atum.principals(id) on delete cascade,
  assistant uuid references atum.principals(id),
  gift_slugs text[] not null default '{}'::text[],
  started_at timestamptz, ends_at timestamptz,
  created_at timestamptz not null default now(),
  check ((started_at is null)=(ends_at is null)),
  check(ends_at is null or ends_at=started_at+interval '7 days'),
  check(gift_slugs <@ array['gigi','cookie','mochi','bailey']::text[])
);
alter table atum_private.matrix_pet_visits enable row level security;
revoke all on atum_private.matrix_pet_visits from public,anon,authenticated,service_role;
-- Snapshot gifts exactly once at rollout, preserving prelaunch choices without
-- fabricating orders, purchases or financial ledger entries.
insert into atum_private.matrix_pet_visits(owner,assistant,gift_slugs)
select p.id,(select a.principal from atum.assistants a where a.owner_principal=p.id and a.is_default limit 1),
  array(select distinct slug from (
    select 'gigi' as slug union all
    select v.value->'pet'->'ref'->>'slug' from atum_private.account_preferences f,
      lateral jsonb_each(coalesce(f.snapshot->'assistants','{}'::jsonb)) v
      where f.owner_principal=p.id and v.value->'pet'->'ref'->>'kind'='bundled'
  ) chosen where slug in ('gigi','cookie','mochi','bailey'))
from atum.principals p where p.kind='human' and p.state='active';

create function atum_private.matrix_pet_owner(p_owner uuid) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  -- Match the Matrix authority lock order.  In particular, a principal may not
  -- be suspended or lose its identity between the ownership check and a
  -- private-pet operation.
  perform 1 from atum.principals p join atum.principal_identities i on i.principal=p.id
    where p.id=p_owner and p.kind='human' and p.state='active' for share of p;
  if not found then raise exception 'matrix_forbidden' using errcode='42501'; end if;
end $$;

-- p_assets is a fresh signed Marketplace projection supplied by the service,
-- never a client input. The only public identity is the authenticated principal.
create function atum_private.matrix_pet_access(p_owner uuid,p_agent uuid,p_ref jsonb,p_assets jsonb)
returns text language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare v atum_private.matrix_pet_visits; ref_kind text:=p_ref->>'kind'; slug text:=p_ref->>'slug';
begin
  if p_assets is null or jsonb_typeof(p_assets)<>'array' then
    raise exception 'matrix_invalid'; end if;
  if jsonb_array_length(p_assets)>1000 then raise exception 'matrix_invalid'; end if;
  if ref_kind='bundled' and slug in ('gigi','cookie','mochi','bailey') then
    select * into v from atum_private.matrix_pet_visits where owner=p_owner;
    if slug=any(v.gift_slugs) or exists(select 1 from jsonb_array_elements(p_assets) a
      where a->>'itemId'='pet/'||slug and a->>'petId'=slug
        and a->>'sha256'~'^[a-f0-9]{64}$') then return 'owned'; end if;
    if slug='gigi' and v.assistant=p_agent and v.started_at is not null and now()<v.ends_at then return 'visiting'; end if;
  elsif ref_kind='personal' then
    if exists(select 1 from atum_private.account_pets p join atum_private.account_pet_blobs b
      on b.owner_principal=p.owner_principal and b.sha256=p.content_sha256
      where p.owner_principal=p_owner and p.pet_id::text=p_ref->>'pet_id' and p.deleted_at is null and b.confirmed
      and exists(select 1 from jsonb_array_elements(p_assets) a where a->>'petId'=p.pet_id::text
        and a->>'requestId'=p.pet_id::text and a->>'sha256'=p.content_sha256)) then return 'owned'; end if;
  end if;
  return null;
end $$;

create function atum.matrix_pet_visit_start(p_owner uuid,p_assistant uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants; v atum_private.matrix_pet_visits;
begin
  a:=atum_private.matrix_owned_assistant(p_owner,p_assistant);
  update atum_private.matrix_pet_visits set started_at=now(),ends_at=now()+interval '7 days'
    where owner=p_owner and assistant=a.principal and started_at is null and not ('gigi'=any(gift_slugs));
  select * into v from atum_private.matrix_pet_visits where owner=p_owner;
  return jsonb_build_object('startedAt',v.started_at,'endsAt',v.ends_at,'serverTime',now());
end $$;

create function atum.matrix_pet_read(p_owner uuid,p_assistant uuid,p_assets jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants; f atum_private.account_preferences; v atum_private.matrix_pet_visits; pet jsonb; access text;
begin
  a:=atum_private.matrix_owned_assistant(p_owner,p_assistant);
  select * into f from atum_private.account_preferences where owner_principal=p_owner;
  select * into v from atum_private.matrix_pet_visits where owner=p_owner;
  pet:=f.snapshot->'assistants'->a.principal::text->'pet';
  access:=atum_private.matrix_pet_access(p_owner,a.principal,pet->'ref',p_assets);
  if pet->'ref'<>'null'::jsonb and access is null then pet:=null; end if;
  return jsonb_build_object('owner',p_owner,'agent',a.principal,'revision',coalesce(f.revision,0),'pet',pet,
    'provenance',case when pet is null then null else f.pet_provenance->a.principal::text end,
    'access',access,'visitEndsAt',case when access='visiting' then v.ends_at else null end,'serverTime',now());
end $$;

create function atum.matrix_pet_write(p_owner uuid,p_assistant uuid,expected_revision bigint,new_pet jsonb,p_assets jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants; f atum_private.account_preferences; next_snapshot jsonb;
begin
  a:=atum_private.matrix_owned_assistant(p_owner,p_assistant);
  if expected_revision is null or expected_revision<0 or expected_revision>9007199254740991 or new_pet is null or
    not atum_private.valid_account_preferences(jsonb_build_object('schema_version',1,'assistants',
      jsonb_build_object(a.principal::text,jsonb_build_object('pet',new_pet)))) then raise exception 'matrix_invalid'; end if;
  if new_pet->'ref'<>'null'::jsonb and atum_private.matrix_pet_access(p_owner,a.principal,new_pet->'ref',p_assets) is null then
    raise exception 'pet_not_owned' using errcode='42501'; end if;
  perform pg_advisory_xact_lock(hashtextextended('matrix-prefs:'||p_owner::text,149));
  select * into f from atum_private.account_preferences where owner_principal=p_owner for update;
  if coalesce(f.revision,0)<>expected_revision then raise exception 'revision_conflict' using errcode='PT409'; end if;
  if f.snapshot->'assistants'->a.principal::text->'pet'=new_pet and f.pet_provenance->>a.principal::text='explicit' then
    return atum.matrix_pet_read(p_owner,p_assistant,p_assets); end if;
  next_snapshot:=jsonb_build_object('schema_version',1,'assistants',coalesce(f.snapshot->'assistants','{}'::jsonb)
    ||jsonb_build_object(a.principal::text,jsonb_build_object('pet',new_pet)));
  insert into atum_private.account_preferences(owner_principal,revision,snapshot,pet_provenance)
    values(p_owner,1,next_snapshot,jsonb_build_object(a.principal::text,'explicit'))
    on conflict(owner_principal) do update set revision=atum_private.account_preferences.revision+1,snapshot=excluded.snapshot,
      pet_provenance=atum_private.account_preferences.pet_provenance||excluded.pet_provenance,updated_at=now();
  return atum.matrix_pet_read(p_owner,p_assistant,p_assets);
end $$;

-- Retain old service signatures safely; they no longer grant unchecked access.
create or replace function atum.matrix_read_agent_pet(p_owner uuid,p_assistant uuid) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$ select atum.matrix_pet_read(p_owner,p_assistant,'[]'::jsonb) $$;
create or replace function atum.matrix_write_agent_pet(p_owner uuid,p_assistant uuid,expected_revision bigint,new_pet jsonb) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$ select atum.matrix_pet_write(p_owner,p_assistant,expected_revision,new_pet,'[]'::jsonb) $$;

create or replace function atum_private.matrix_seed_default_pet() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare f atum_private.account_preferences; initial_pet jsonb;
begin
  if new.owner_principal is null or not new.is_default then return new; end if;
  perform pg_advisory_xact_lock(hashtextextended('matrix-prefs:'||new.owner_principal::text,149));
  insert into atum_private.matrix_pet_visits(owner,assistant) values(new.owner_principal,new.principal) on conflict(owner) do nothing;
  select * into f from atum_private.account_preferences where owner_principal=new.owner_principal for update;
  if f.snapshot->'assistants' ? new.principal::text then return new; end if;
  initial_pet:=jsonb_build_object('pet',jsonb_build_object('ref',jsonb_build_object('kind','bundled','slug','gigi'),'enabled',true,'scale',1));
  insert into atum_private.account_preferences(owner_principal,revision,snapshot,pet_provenance)
    values(new.owner_principal,1,jsonb_build_object('schema_version',1,'assistants',jsonb_build_object(new.principal::text,initial_pet)),
      jsonb_build_object(new.principal::text,'default'))
    on conflict(owner_principal) do update set revision=atum_private.account_preferences.revision+1,
      snapshot=jsonb_build_object('schema_version',1,'assistants',coalesce(atum_private.account_preferences.snapshot->'assistants','{}'::jsonb)
        ||excluded.snapshot->'assistants'),pet_provenance=atum_private.account_preferences.pet_provenance||excluded.pet_provenance,updated_at=now();
  return new;
end $$;

create function atum.matrix_pet_library(p_owner uuid,p_assets jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform atum_private.matrix_pet_owner(p_owner);
  return jsonb_build_object('pets',coalesce((select jsonb_agg(atum_private.account_pet_record(p) order by p.updated_at desc)
    from atum_private.account_pets p where p.owner_principal=p_owner and p.deleted_at is null
    and atum_private.matrix_pet_access(p_owner,null,jsonb_build_object('kind','personal','pet_id',p.pet_id),p_assets)='owned'),'[]'::jsonb));
end $$;

create function atum.matrix_pet_stage(p_owner uuid,p_pet uuid,p_sha256 text,p_bytes integer,p_name text,p_description text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.account_pet_blobs; p atum_private.account_pets;
begin
  perform atum_private.matrix_pet_owner(p_owner);
  if p_pet is null or p_sha256 is null or p_sha256!~'^[a-f0-9]{64}$' or p_bytes is null or p_bytes not between 1 and 4300000
    or p_name is null or btrim(p_name)='' or octet_length(p_name)>400 or p_description is null or octet_length(p_description)>8000 then
    raise exception 'matrix_invalid'; end if;
  if atum_private.account_pet_content_catalog_owned(p_sha256) then raise exception 'catalog_owned' using errcode='42501'; end if;
  perform pg_advisory_xact_lock(hashtextextended('matrix-pet-content:'||p_owner::text,170));
  select * into p from atum_private.account_pets where pet_id=p_pet;
  if found then
    if p.owner_principal is distinct from p_owner or p.content_sha256<>p_sha256 or p.display_name<>p_name or p.description<>p_description
      or p.byte_size<>p_bytes or p.deleted_at is not null then raise exception 'revision_conflict' using errcode='PT409'; end if;
    return atum_private.account_pet_record(p);
  end if;
  if (select count(*) from atum_private.account_pets where owner_principal=p_owner)>=500 then raise exception 'payload_too_large' using errcode='54000'; end if;
  select * into b from atum_private.account_pet_blobs where owner_principal=p_owner and sha256=p_sha256;
  if found and b.byte_size<>p_bytes then raise exception 'matrix_invalid'; end if;
  if not found then
    if (select coalesce(sum(byte_size),0) from atum_private.account_pet_blobs where owner_principal=p_owner)+p_bytes>134217728 then
      raise exception 'payload_too_large' using errcode='54000'; end if;
    insert into atum_private.account_pet_blobs(owner_principal,sha256,byte_size,confirmed) values(p_owner,p_sha256,p_bytes,false);
  end if;
  insert into atum_private.account_pets(pet_id,owner_principal,revision,display_name,description,content_sha256,byte_size)
    values(p_pet,p_owner,1,p_name,p_description,p_sha256,p_bytes) returning * into p;
  return atum_private.account_pet_record(p);
end $$;

create function atum.matrix_pet_content(p_owner uuid,p_sha256 text,p_assets jsonb,p_confirm boolean default false) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform atum_private.matrix_pet_owner(p_owner);
  if p_confirm is null then raise exception 'matrix_invalid'; end if;
  if p_confirm then
    update atum_private.account_pet_blobs set confirmed=true where owner_principal=p_owner and sha256=p_sha256;
    if not found then raise exception 'pet_not_found' using errcode='P0002'; end if;
    return jsonb_build_object('status','available');
  end if;
  if not exists(select 1 from atum_private.account_pets p where p.owner_principal=p_owner and p.content_sha256=p_sha256
    and atum_private.matrix_pet_access(p_owner,null,jsonb_build_object('kind','personal','pet_id',p.pet_id),p_assets)='owned') then
    raise exception 'pet_not_found' using errcode='P0002'; end if;
  return jsonb_build_object('storage_path','p/'||p_owner::text||'/'||p_sha256||'.json');
end $$;

create function atum.matrix_pet_catalog(p_owner uuid,p_assistant uuid,p_assets jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants; v atum_private.matrix_pet_visits; access text; items jsonb:='[]'; slug text;
begin
  a:=atum_private.matrix_owned_assistant(p_owner,p_assistant);
  select * into v from atum_private.matrix_pet_visits where owner=p_owner;
  foreach slug in array array['gigi','cookie','mochi','bailey'] loop
    access:=atum_private.matrix_pet_access(p_owner,a.principal,jsonb_build_object('kind','bundled','slug',slug),p_assets);
    items:=items||jsonb_build_array(jsonb_build_object('ref',jsonb_build_object('kind','bundled','slug',slug),
      'slug',slug,'name',initcap(slug),'access',coalesce(access,'available'),
      'visitEndsAt',case when access='visiting' then v.ends_at else null end));
  end loop;
  access:=atum_private.matrix_pet_access(p_owner,a.principal,jsonb_build_object('kind','bundled','slug','gigi'),p_assets);
  return jsonb_build_object('owner',p_owner,'agent',a.principal,'serverTime',now(),'items',items,
    'personal',atum.matrix_pet_library(p_owner,p_assets)->'pets','visit',jsonb_build_object('state',case when access='owned' then 'owned'
      when access='visiting' then 'visiting' when v.assistant=a.principal and v.ends_at<=now() then 'expired' else 'none' end,
      'startedAt',v.started_at,'endsAt',v.ends_at));
end $$;

create table atum_private.matrix_pet_subsidy_policy (
  singleton boolean primary key default true check(singleton),enabled boolean not null default false,
  daily_limit integer not null default 1000 check(daily_limit between 0 and 10000)
);
insert into atum_private.matrix_pet_subsidy_policy default values;
create table atum_private.matrix_pet_draft_rounds (
  operation uuid primary key,owner uuid not null references atum.principals(id),created_at timestamptz not null default now(),
  expires_at timestamptz not null default now()+interval '120 seconds', calls integer not null default 0 check(calls between 0 and 2),
  reserved bigint not null default 0 check(reserved between 0 and 20000000000)
);
create index matrix_pet_draft_owner_time on atum_private.matrix_pet_draft_rounds(owner,created_at);
create index matrix_pet_draft_time on atum_private.matrix_pet_draft_rounds(created_at);
create table atum_private.matrix_pet_draft_calls (
  reservation uuid primary key default gen_random_uuid(),operation uuid not null references atum_private.matrix_pet_draft_rounds(operation),
  ceiling bigint not null check(ceiling>0),amount bigint check(amount>=0 and amount<=ceiling),created_at timestamptz not null default now()
);
alter table atum_private.matrix_pet_subsidy_policy enable row level security;
alter table atum_private.matrix_pet_draft_rounds enable row level security;
alter table atum_private.matrix_pet_draft_calls enable row level security;
revoke all on atum_private.matrix_pet_subsidy_policy,atum_private.matrix_pet_draft_rounds,atum_private.matrix_pet_draft_calls from public,anon,authenticated,service_role,ledger_service;

create function atum.matrix_pet_draft_reserve(p_owner uuid,p_operation uuid,p_ceiling bigint) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.matrix_pet_draft_rounds; c uuid; rounds integer; today timestamptz:=date_trunc('day',now() at time zone 'UTC') at time zone 'UTC';
begin
  perform atum_private.matrix_pet_owner(p_owner);
  if p_operation is null or p_ceiling is null or p_ceiling not between 1 and 10000000000 then raise exception 'matrix_invalid'; end if;
  perform pg_advisory_xact_lock(hashtextextended('pet-subsidy-day',170));
  if not (select enabled from atum_private.matrix_pet_subsidy_policy where singleton) then raise exception 'pet_unavailable' using errcode='42501'; end if;
  select * into r from atum_private.matrix_pet_draft_rounds where operation=p_operation for update;
  if not found then
    select count(*) into rounds from atum_private.matrix_pet_draft_rounds where owner=p_owner and created_at>=today;
    if rounds>=3 or (select count(*) from atum_private.matrix_pet_draft_rounds where created_at>=today)>=
      (select daily_limit from atum_private.matrix_pet_subsidy_policy where singleton) then raise exception 'pet_daily_limit' using errcode='PT429'; end if;
    insert into atum_private.matrix_pet_draft_rounds(operation,owner) values(p_operation,p_owner) returning * into r;
  end if;
  if r.owner<>p_owner or r.expires_at<=now() or r.calls>=2 or r.reserved+p_ceiling>20000000000 then
    raise exception 'pet_draft_denied' using errcode='42501'; end if;
  update atum_private.matrix_pet_draft_rounds set calls=calls+1,reserved=reserved+p_ceiling where operation=p_operation;
  insert into atum_private.matrix_pet_draft_calls(operation,ceiling) values(p_operation,p_ceiling) returning reservation into c;
  return jsonb_build_object('reservation',c,'expiresAt',r.expires_at);
end $$;
create function atum.matrix_pet_draft_settle(p_reservation uuid,p_amount bigint) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.matrix_pet_draft_calls;
begin
  select * into c from atum_private.matrix_pet_draft_calls where reservation=p_reservation for update;
  if not found or p_amount is null or p_amount<0 or p_amount>c.ceiling then raise exception 'matrix_invalid'; end if;
  if c.amount is not null and c.amount<>p_amount then raise exception 'revision_conflict' using errcode='PT409'; end if;
  update atum_private.matrix_pet_draft_calls set amount=p_amount where reservation=p_reservation;
  return jsonb_build_object('reservation',p_reservation,'amount',p_amount);
end $$;
create function atum.matrix_pet_rounds_left(p_owner uuid) returns integer
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform atum_private.matrix_pet_owner(p_owner);
  if not (select enabled from atum_private.matrix_pet_subsidy_policy where singleton) then return 0; end if;
  return greatest(0,3-(select count(*)::integer from atum_private.matrix_pet_draft_rounds where owner=p_owner
    and created_at>=date_trunc('day',now() at time zone 'UTC') at time zone 'UTC'));
end $$;

revoke all on function atum_private.matrix_pet_owner(uuid),atum_private.matrix_pet_access(uuid,uuid,jsonb,jsonb) from public,anon,authenticated,service_role,ledger_service;
revoke all on function atum.matrix_pet_visit_start(uuid,uuid),atum.matrix_pet_read(uuid,uuid,jsonb),
  atum.matrix_pet_write(uuid,uuid,bigint,jsonb,jsonb),atum.matrix_pet_library(uuid,jsonb),
  atum.matrix_pet_stage(uuid,uuid,text,integer,text,text),atum.matrix_pet_content(uuid,text,jsonb,boolean),
  atum.matrix_pet_catalog(uuid,uuid,jsonb),atum.matrix_pet_rounds_left(uuid),
  atum.matrix_pet_draft_reserve(uuid,uuid,bigint),atum.matrix_pet_draft_settle(uuid,bigint) from public,anon,authenticated;
grant execute on function atum.matrix_pet_visit_start(uuid,uuid),atum.matrix_pet_read(uuid,uuid,jsonb),
  atum.matrix_pet_write(uuid,uuid,bigint,jsonb,jsonb),atum.matrix_pet_library(uuid,jsonb),
  atum.matrix_pet_stage(uuid,uuid,text,integer,text,text),atum.matrix_pet_content(uuid,text,jsonb,boolean),
  atum.matrix_pet_catalog(uuid,uuid,jsonb),atum.matrix_pet_rounds_left(uuid) to service_role;
grant execute on function atum.matrix_pet_draft_reserve(uuid,uuid,bigint),atum.matrix_pet_draft_settle(uuid,bigint) to service_role,ledger_service;
commit;
