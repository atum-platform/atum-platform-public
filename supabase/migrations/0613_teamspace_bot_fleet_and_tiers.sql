-- Company-owned fleet authority. New identities start without a Matrix session.
begin;
set local lock_timeout = '5s';

alter table atum_private.company_workspaces
  add column bot_fleet_cap integer not null default 3 check (bot_fleet_cap between 1 and 25);

alter table atum.matrix_executors drop constraint matrix_executors_kind_check,
  add constraint matrix_executors_kind_check
    check (kind in ('local','cloud','owner_reader','company_ai','company_private_cos','company_agent','company_bot'));
alter table atum_private.cloud_enrollments drop constraint cloud_enrollments_kind_check,
  drop constraint cloud_enrollments_check,
  add constraint cloud_enrollments_kind_check
    check (kind in ('cloud','owner_reader','company_ai','company_private_cos','company_agent','company_bot')),
  add constraint cloud_enrollments_check check ((kind = 'owner_reader') = (agent is null));

-- Private membership alone does not establish a privileged audience.
-- The trusted room controller must enforce the declared audience before joining a bot.
alter table atum_private.company_channels
  add column bot_audience_tier text not null default 'members'
  check (bot_audience_tier in ('owner_admin','leadership','members','external')
    and (visibility = 'private' or bot_audience_tier = 'members'));

create table atum_private.company_bots (
  id uuid primary key default gen_random_uuid(),
  company uuid not null references atum_private.company_workspaces(principal) on delete cascade,
  agent uuid not null unique references atum.principals(id) on delete cascade,
  executor uuid unique references atum.matrix_executors(id) on delete set null,
  home uuid not null unique default gen_random_uuid(),
  bot_kind text not null check (bot_kind in ('cos','specialist','custom','front_desk')),
  audience_tier text not null check (audience_tier in ('owner_admin','leadership','members','external')),
  is_default_cos boolean not null default false check (not is_default_cos or (bot_kind = 'cos' and audience_tier = 'owner_admin')),
  hire_id uuid unique references atum_private.company_agent_hires(id) on delete set null,
  display_name text not null check (length(btrim(display_name)) between 1 and 120),
  role_title text not null check (length(btrim(role_title)) between 1 and 120),
  avatar_mode text not null default 'company_logo' check (avatar_mode in ('company_logo','custom')),
  avatar_url text check (length(avatar_url) <= 2048 and avatar_url ~ '^(https://|mxc://)[^[:space:]]+$'),
  handle text unique check (handle ~ '^[a-z][a-z0-9_]{2,27}_bot$'),
  model_alias text not null default 'openai/gpt-6-luna' check (model_alias = 'openai/gpt-6-luna'),
  soul_md text not null default '' check (octet_length(soul_md) <= 65536),
  public_bio text check (length(public_bio) <= 4000),
  state text not null default 'provisioning' check (state in ('provisioning','active','paused','retired')),
  created_by uuid references atum.principals(id) on delete set null,
  revision bigint not null default 1 check (revision between 1 and 9007199254740991),
  created_at timestamptz not null default clock_timestamp(),
  retired_at timestamptz,
  unique (company,id),
  check ((state = 'retired') = (retired_at is not null)),
  check ((avatar_mode = 'custom') = (avatar_url is not null))
);
create unique index company_bots_one_default_cos on atum_private.company_bots(company)
  where is_default_cos and state <> 'retired';
create index company_bots_created_by_idx on atum_private.company_bots(created_by);

create table atum_private.company_bot_channel_admissions (
  company uuid not null,
  bot uuid not null,
  channel uuid not null,
  active boolean not null default true,
  admitted_by uuid references atum.principals(id) on delete set null,
  revision bigint not null default 1 check (revision between 1 and 9007199254740991),
  primary key (company,bot,channel),
  foreign key (company,bot) references atum_private.company_bots(company,id) on delete cascade,
  foreign key (company,channel) references atum_private.company_channels(company,id) on delete cascade
);
create index company_bot_admissions_channel_idx on atum_private.company_bot_channel_admissions(company,channel);

create table atum_private.company_channel_leads (
  company uuid not null,
  channel uuid not null,
  member uuid not null,
  active boolean not null default true,
  revision bigint not null default 1 check (revision between 1 and 9007199254740991),
  primary key (company,channel,member),
  foreign key (company,channel) references atum_private.company_channels(company,id) on delete cascade,
  foreign key (company,member) references atum_private.company_memberships(company,member) on delete cascade
);
create index company_channel_leads_member_idx on atum_private.company_channel_leads(company,member);

alter table atum_private.company_bots enable row level security;
alter table atum_private.company_bot_channel_admissions enable row level security;
alter table atum_private.company_channel_leads enable row level security;
revoke all on atum_private.company_bots, atum_private.company_bot_channel_admissions, atum_private.company_channel_leads
  from public, anon, authenticated, service_role;

-- Extend the reviewed definition validator's model list without changing any
-- historical accepted definitions. The listing stores the alias in two places.
do $$
declare original text; updated text;
begin
  original := pg_get_functiondef('atum_private.valid_assistant_definition(jsonb)'::regprocedure);
  updated := replace(original, 'value->>''model_alias'' not in (',
    'value->>''model_alias'' not in (''openai/gpt-6-luna'',');
  if updated = original then raise exception '0613 definition validator predecessor drift'; end if;
  execute updated;
end $$;
revoke all on function atum_private.valid_assistant_definition(jsonb) from public, anon, authenticated, service_role;

update atum_private.company_agent_listings
set model = 'openai/gpt-6-luna',
  definition = jsonb_set(definition, '{model_alias}', to_jsonb('openai/gpt-6-luna'::text))
where offer_id = 'c1947ede-839f-442e-b5dd-b1d851d2dc9d'
  and (model is distinct from 'openai/gpt-6-luna'
    or definition->>'model_alias' is distinct from 'openai/gpt-6-luna');

-- Project the live predecessor rows without copying credentials, changing the
-- legacy runtime's audience, or creating competing lifecycle authorities.
create view atum_private.company_bot_legacy_fleet with (security_invoker = true) as
select a.company, a.agent as id, a.agent, a.executor, null::uuid as home, null::uuid as hire_id,
  'cos'::text as bot_kind, 'members'::text as audience_tier,
  'Chief of Staff'::text as display_name, a.revision,
  case when not a.enabled or a.state = 'paused' then 'paused'
       when a.state = 'ready' then 'active' else 'provisioning' end as state
from atum_private.company_ai_agents a
union all
select h.company, h.id, h.agent, h.executor, h.home, h.id, 'specialist', 'members',
  coalesce(l.display_name, 'Specialist'), h.revision,
  case h.state when 'ready' then 'active' when 'paused' then 'paused'
    when 'ending' then 'paused' when 'ended' then 'retired' else 'provisioning' end
from atum_private.company_agent_hires h
left join atum_private.company_agent_listings l on l.offer_id = h.offer_id;
revoke all on atum_private.company_bot_legacy_fleet from public, anon, authenticated, service_role;

create function atum_private.company_fleet_admin(p_actor uuid, p_company uuid) returns integer
language plpgsql set search_path = pg_catalog, pg_temp as $$
declare cap integer;
begin
  -- The workspace row serializes cap checks and company administration changes.
  select bot_fleet_cap into cap from atum_private.company_workspaces
  where principal = p_company and retired_at is null for update;
  if not found or atum_private.company_role_v13(p_actor,p_company) not in ('owner','admin')
    or not exists (select 1 from atum.principals where id = p_company and kind = 'organization' and state = 'active')
  then raise exception 'matrix_denied'; end if;
  return cap;
end $$;

create function atum_private.company_bot_projection(b atum_private.company_bots) returns jsonb
language sql stable set search_path = pg_catalog, pg_temp as $$
  select to_jsonb(b) - 'created_by' || jsonb_build_object('avatar_url',
    case b.avatar_mode when 'company_logo' then w.avatar_uri else b.avatar_url end,
    'channels', coalesce((select jsonb_agg(jsonb_build_object('channel',a.channel,'active',a.active,'revision',a.revision) order by a.channel)
      from atum_private.company_bot_channel_admissions a where a.company = b.company and a.bot = b.id), '[]'::jsonb))
  from atum_private.company_workspaces w where w.principal = b.company
$$;

create function atum_private.company_default_cos(p_company uuid, p_creator uuid) returns atum_private.company_bots
language plpgsql set search_path = pg_catalog, pg_temp as $$
declare b atum_private.company_bots; new_agent uuid;
begin
  perform 1 from atum_private.company_workspaces where principal = p_company and retired_at is null for update;
  if not found then raise exception 'matrix_denied'; end if;
  select * into b from atum_private.company_bots
  where company = p_company and is_default_cos and state <> 'retired';
  if not found then
    insert into atum.principals(kind) values ('agent') returning id into new_agent;
    insert into atum_private.company_bots(company,agent,bot_kind,audience_tier,is_default_cos,display_name,role_title,created_by)
    values (p_company,new_agent,'cos','owner_admin',true,'Chief of Staff','Chief of Staff',p_creator)
    returning * into b;
  end if;
  return b;
end $$;

create function atum_private.company_default_cos_on_create() returns trigger
language plpgsql set search_path = pg_catalog, pg_temp as $$
begin
  if new.retired_at is null then perform atum_private.company_default_cos(new.principal,new.created_by); end if;
  return null;
end $$;

create trigger company_default_cos_on_create after insert on atum_private.company_workspaces
for each row execute function atum_private.company_default_cos_on_create();
do $$
declare w record;
begin
  for w in select principal, created_by from atum_private.company_workspaces where retired_at is null order by principal
  loop
    perform atum_private.company_default_cos(w.principal,w.created_by);
  end loop;
end $$;

create function atum.company_bot_ensure_default_cos(p_actor uuid, p_company uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  perform atum_private.company_fleet_admin(p_actor,p_company);
  return atum_private.company_bot_projection(atum_private.company_default_cos(p_company,p_actor));
end $$;

create function atum.company_bot_list(p_actor uuid, p_company uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare cap integer; fleet jsonb;
begin
  cap := atum_private.company_fleet_admin(p_actor,p_company);
  select coalesce(jsonb_agg(bot order by bot->>'id'), '[]'::jsonb) into fleet from (
    select atum_private.company_bot_projection(b) as bot from atum_private.company_bots b where b.company = p_company
    union all
    select to_jsonb(l) || jsonb_build_object('legacy',true,'is_default_cos',false,'channels',
      coalesce((select jsonb_agg(jsonb_build_object('channel',a.channel,'active',a.active,'revision',a.revision))
        from atum_private.company_agent_admissions a where a.company = l.company and a.hire = l.hire_id), '[]'::jsonb))
    from atum_private.company_bot_legacy_fleet l where l.company = p_company
      and not exists (select 1 from atum_private.company_bots b where b.agent = l.agent)
  ) rows;
  return jsonb_build_object('fleet_cap',cap,'bots',fleet);
end $$;

create function atum_private.company_bot_profile_valid(p_input jsonb) returns boolean
language sql immutable set search_path = pg_catalog, pg_temp as $$
  select coalesce(jsonb_typeof(p_input) = 'object' and not exists (
    select 1 from jsonb_each(case when jsonb_typeof(p_input) = 'object' then p_input else '{}'::jsonb end) f
    where not case
      when f.key in ('avatarUrl','handle','publicBio') then jsonb_typeof(f.value) in ('string','null')
      when f.key in ('displayName','roleTitle','avatarMode','modelAlias','soulMd','botKind','audienceTier','state')
        then jsonb_typeof(f.value) = 'string'
      else false end
  ),false)
$$;

create function atum.company_bot_create(p_actor uuid, p_company uuid, p_input jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare cap integer; new_agent uuid; b atum_private.company_bots;
begin
  cap := atum_private.company_fleet_admin(p_actor,p_company);
  if not atum_private.company_bot_profile_valid(p_input)
    or not p_input ?& array['botKind','audienceTier','displayName','roleTitle']
    or p_input ? 'state' then raise exception 'matrix_invalid'; end if;
  if (select count(*) from (
    select agent from atum_private.company_bots where company = p_company and state <> 'retired'
    union
    select l.agent from atum_private.company_bot_legacy_fleet l where l.company = p_company and l.state <> 'retired'
      and not exists (select 1 from atum_private.company_bots stored where stored.agent = l.agent)
  ) fleet) >= cap then raise exception 'fleet_cap_reached' using errcode = 'PT409'; end if;
  insert into atum.principals(kind) values ('agent') returning id into new_agent;
  insert into atum_private.company_bots(company,agent,bot_kind,audience_tier,display_name,role_title,
    avatar_mode,avatar_url,handle,model_alias,soul_md,public_bio,created_by)
  values (p_company,new_agent,p_input->>'botKind',p_input->>'audienceTier',p_input->>'displayName',p_input->>'roleTitle',
    coalesce(p_input->>'avatarMode','company_logo'),p_input->>'avatarUrl',p_input->>'handle',
    coalesce(p_input->>'modelAlias','openai/gpt-6-luna'),coalesce(p_input->>'soulMd',''),p_input->>'publicBio',p_actor)
  returning * into b;
  return atum_private.company_bot_projection(b);
exception
  when check_violation or not_null_violation then raise exception 'matrix_invalid';
  when unique_violation then raise exception 'fleet_conflict' using errcode = 'PT409';
end $$;

create function atum.company_bot_update(p_actor uuid, p_company uuid, p_bot uuid, p_expected_revision bigint, p_input jsonb)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare b atum_private.company_bots;
begin
  perform atum_private.company_fleet_admin(p_actor,p_company);
  if not atum_private.company_bot_profile_valid(p_input) or p_input = '{}'::jsonb
    or p_input ?| array['botKind','audienceTier']
    or (p_input ? 'state' and p_input->>'state' not in ('active','paused'))
  then raise exception 'matrix_invalid'; end if;
  select * into b from atum_private.company_bots where company = p_company and id = p_bot for update;
  if not found then raise exception 'matrix_not_found'; end if;
  if b.revision is distinct from p_expected_revision or b.state = 'retired'
  then raise exception 'fleet_conflict' using errcode = 'PT409'; end if;
  if p_input->>'state' = 'active' then
    perform 1 from atum.matrix_executors where id = b.executor and state = 'active' for share;
    if not found or b.state <> 'paused'
    then raise exception 'fleet_conflict' using errcode = 'PT409'; end if;
  end if;
  update atum_private.company_bots set
    display_name = coalesce(p_input->>'displayName',b.display_name),
    role_title = coalesce(p_input->>'roleTitle',b.role_title),
    avatar_mode = coalesce(p_input->>'avatarMode',b.avatar_mode),
    avatar_url = case when p_input->>'avatarMode' = 'company_logo' then null
      when p_input ? 'avatarUrl' then p_input->>'avatarUrl' else b.avatar_url end,
    handle = case when p_input ? 'handle' then p_input->>'handle' else b.handle end,
    model_alias = coalesce(p_input->>'modelAlias',b.model_alias),
    soul_md = coalesce(p_input->>'soulMd',b.soul_md),
    public_bio = case when p_input ? 'publicBio' then p_input->>'publicBio' else b.public_bio end,
    state = coalesce(p_input->>'state',b.state), revision = b.revision + 1
  where id = b.id returning * into b;
  return atum_private.company_bot_projection(b);
exception
  when check_violation then raise exception 'matrix_invalid';
  when unique_violation then raise exception 'fleet_conflict' using errcode = 'PT409';
end $$;

create function atum.company_bot_retire(p_actor uuid, p_company uuid, p_bot uuid, p_expected_revision bigint)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare b atum_private.company_bots;
begin
  perform atum_private.company_fleet_admin(p_actor,p_company);
  select * into b from atum_private.company_bots where company = p_company and id = p_bot for update;
  if not found then raise exception 'matrix_not_found'; end if;
  if b.revision is distinct from p_expected_revision or b.state = 'retired' or b.is_default_cos
  then raise exception 'fleet_conflict' using errcode = 'PT409'; end if;
  update atum_private.company_bots set state = 'retired', retired_at = clock_timestamp(), revision = b.revision + 1
  where id = b.id returning * into b;
  return atum_private.company_bot_projection(b);
end $$;

create function atum_private.company_bot_guard() returns trigger
language plpgsql set search_path = pg_catalog, pg_temp as $$
begin
  if tg_op = 'UPDATE' and (new.company,new.agent,new.home,new.audience_tier,new.is_default_cos)
    is distinct from (old.company,old.agent,old.home,old.audience_tier,old.is_default_cos)
  then raise exception 'fleet_identity_immutable'; end if;
  if new.executor is not null and not exists (
    select 1 from atum.matrix_executors e join atum.matrix_agents a
      on a.principal = e.agent and a.owner = e.owner
    where e.id = new.executor and e.kind = 'company_bot' and a.owner = new.company and a.principal = new.agent
  ) then raise exception 'fleet_executor_mismatch'; end if;
  if new.hire_id is not null and not exists (
    select 1 from atum_private.company_agent_hires h where h.id = new.hire_id
      and h.company = new.company and h.agent = new.agent and new.audience_tier = 'members'
  ) then raise exception 'fleet_hire_mismatch'; end if;
  if new.state = 'active' and (new.executor is null or not exists (
    select 1 from atum.matrix_executors e where e.id = new.executor and e.state = 'active'
  )) then
    if tg_op <> 'UPDATE' or new.executor is not null or old.executor is null then
      raise exception 'fleet_executor_required';
    end if;
    -- The executor FK can clear a deleted executor during erasure.
    new.state := 'paused';
    new.revision := new.revision + 1;
  end if;
  return new;
end $$;
create trigger company_bot_guard before insert or update of company,agent,home,audience_tier,is_default_cos,executor,hire_id,state
on atum_private.company_bots
for each row execute function atum_private.company_bot_guard();

create function atum_private.company_bot_retired() returns trigger
language plpgsql set search_path = pg_catalog, pg_temp as $$
begin
  update atum_private.company_bot_channel_admissions set active = false, revision = revision + 1
  where company = new.company and bot = new.id and active;
  return null;
end $$;
create trigger company_bot_retired after update of state on atum_private.company_bots
for each row when (new.state = 'retired' and old.state <> 'retired')
execute function atum_private.company_bot_retired();

create function atum_private.company_bot_admission_guard() returns trigger
language plpgsql set search_path = pg_catalog, pg_temp as $$
declare bot_tier text; channel_tier text;
begin
  select audience_tier into bot_tier from atum_private.company_bots
  where company = new.company and id = new.bot and state <> 'retired' for share;
  -- Provenance deletion can update an inactive row after a channel is archived.
  if new.active then
    select bot_audience_tier into channel_tier from atum_private.company_channels
    where company = new.company and id = new.channel and state = 'active' for share;
    if bot_tier is null or channel_tier is distinct from bot_tier
    then raise exception 'fleet_channel_incompatible' using errcode = 'PT409'; end if;
  end if;
  return new;
end $$;
create trigger company_bot_admission_guard before insert or update of company,bot,channel,active
on atum_private.company_bot_channel_admissions
for each row execute function atum_private.company_bot_admission_guard();

create function atum_private.company_bot_channel_write(p_actor uuid, p_company uuid, p_bot uuid, p_channel uuid,
  p_expected_revision bigint, p_active boolean) returns jsonb
language plpgsql set search_path = pg_catalog, pg_temp as $$
declare a atum_private.company_bot_channel_admissions;
begin
  perform atum_private.company_fleet_admin(p_actor,p_company);
  perform 1 from atum_private.company_bots where company = p_company and id = p_bot for share;
  if not found then raise exception 'matrix_not_found'; end if;
  perform 1 from atum_private.company_channels where company = p_company and id = p_channel for share;
  if not found then raise exception 'matrix_not_found'; end if;
  select * into a from atum_private.company_bot_channel_admissions
    where company = p_company and bot = p_bot and channel = p_channel for update;
  if coalesce(a.revision,0) is distinct from p_expected_revision
    or (not p_active and a.active is distinct from true)
  then raise exception 'fleet_conflict' using errcode = 'PT409'; end if;
  insert into atum_private.company_bot_channel_admissions(company,bot,channel,active,admitted_by)
    values (p_company,p_bot,p_channel,p_active,p_actor)
    on conflict (company,bot,channel) do update set active = excluded.active,
      admitted_by = case when excluded.active then excluded.admitted_by else company_bot_channel_admissions.admitted_by end,
      revision = company_bot_channel_admissions.revision + 1
    returning * into a;
  return to_jsonb(a) - 'admitted_by';
end $$;

create function atum.company_bot_channel_admit(p_actor uuid,p_company uuid,p_bot uuid,p_channel uuid,p_expected_revision bigint)
returns jsonb language sql security definer set search_path = pg_catalog, pg_temp as $$
  select atum_private.company_bot_channel_write(p_actor,p_company,p_bot,p_channel,p_expected_revision,true)
$$;
create function atum.company_bot_channel_revoke(p_actor uuid,p_company uuid,p_bot uuid,p_channel uuid,p_expected_revision bigint)
returns jsonb language sql security definer set search_path = pg_catalog, pg_temp as $$
  select atum_private.company_bot_channel_write(p_actor,p_company,p_bot,p_channel,p_expected_revision,false)
$$;

create function atum_private.company_channel_lead_write(p_actor uuid,p_company uuid,p_channel uuid,p_member uuid,
  p_expected_revision bigint,p_active boolean) returns jsonb
language plpgsql set search_path = pg_catalog, pg_temp as $$
declare l atum_private.company_channel_leads; member_epoch bigint;
begin
  perform atum_private.company_fleet_admin(p_actor,p_company);
  select m.admission_epoch into member_epoch
  from atum_private.company_memberships m join atum.principals p on p.id = m.member
  where m.company = p_company and m.member = p_member and m.state = 'active'
    and p.kind = 'human' and p.state = 'active' for share of m,p;
  if not found then raise exception 'matrix_not_found'; end if;
  perform 1 from atum_private.company_channels c join atum_private.company_channel_admissions a
    on a.company = c.company and a.channel = c.id
  where c.company = p_company and c.id = p_channel and c.state = 'active'
    and c.bot_audience_tier in ('members','leadership') and a.member = p_member and a.state = 'active'
    and a.membership_epoch = member_epoch
  for share of c,a;
  if not found then raise exception 'matrix_not_found'; end if;
  select * into l from atum_private.company_channel_leads
    where company = p_company and channel = p_channel and member = p_member for update;
  if coalesce(l.revision,0) is distinct from p_expected_revision
    or (not p_active and l.active is distinct from true)
  then raise exception 'fleet_conflict' using errcode = 'PT409'; end if;
  insert into atum_private.company_channel_leads(company,channel,member,active)
    values (p_company,p_channel,p_member,p_active)
    on conflict (company,channel,member) do update set active = excluded.active,
      revision = company_channel_leads.revision + 1 returning * into l;
  return to_jsonb(l);
end $$;

create function atum.company_channel_lead_set(p_actor uuid,p_company uuid,p_channel uuid,p_member uuid,p_expected_revision bigint)
returns jsonb language sql security definer set search_path = pg_catalog, pg_temp as $$
  select atum_private.company_channel_lead_write(p_actor,p_company,p_channel,p_member,p_expected_revision,true)
$$;
create function atum.company_channel_lead_remove(p_actor uuid,p_company uuid,p_channel uuid,p_member uuid,p_expected_revision bigint)
returns jsonb language sql security definer set search_path = pg_catalog, pg_temp as $$
  select atum_private.company_channel_lead_write(p_actor,p_company,p_channel,p_member,p_expected_revision,false)
$$;

create function atum.company_effective_tier(p_company uuid,p_actor uuid,p_channel uuid) returns text
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare actor_role text; channel_tier text;
begin
  actor_role := atum_private.company_role_v13(p_actor,p_company);
  if not exists (select 1 from atum.principals where id = p_company and state = 'active')
  then raise exception 'matrix_denied'; end if;
  if p_channel is not null then
    select bot_audience_tier into channel_tier from atum_private.company_channels
    where company = p_company and id = p_channel and state = 'active';
    if not found or channel_tier = 'external' then raise exception 'matrix_denied'; end if;
  end if;
  if actor_role in ('owner','admin') then return 'owner_admin'; end if;
  if p_channel is null then return 'members'; end if;
  if channel_tier = 'owner_admin' or not atum_private.company_channel_audience(p_actor,p_company,p_channel)
  then raise exception 'matrix_denied'; end if;
  if exists (select 1 from atum_private.company_channel_leads
    where company = p_company and channel = p_channel and member = p_actor and active)
  then return 'team_lead'; end if;
  if channel_tier = 'leadership' then raise exception 'matrix_denied'; end if;
  return 'members';
end $$;

create function atum_private.company_fleet_channel_cleanup() returns trigger
language plpgsql set search_path = pg_catalog, pg_temp as $$
begin
  delete from atum_private.company_channel_leads where company = new.company and channel = new.id;
  update atum_private.company_bot_channel_admissions set active = false, revision = revision + 1
    where company = new.company and channel = new.id and active;
  return null;
end $$;
create trigger company_fleet_channel_cleanup after update on atum_private.company_channels
for each row when ((new.state = 'archived' and old.state <> 'archived')
  or new.bot_audience_tier is distinct from old.bot_audience_tier)
execute function atum_private.company_fleet_channel_cleanup();

create function atum_private.company_fleet_member_cleanup() returns trigger
language plpgsql set search_path = pg_catalog, pg_temp as $$
begin
  delete from atum_private.company_channel_leads where company = new.company and member = new.member;
  return null;
end $$;
create trigger company_fleet_member_cleanup after update of state,admission_epoch on atum_private.company_memberships
for each row when (old.state = 'active' and (new.state <> 'active' or new.admission_epoch <> old.admission_epoch))
execute function atum_private.company_fleet_member_cleanup();

-- Releasing a human channel admission also removes its lead authority.
create function atum_private.company_fleet_channel_member_cleanup() returns trigger
language plpgsql set search_path = pg_catalog, pg_temp as $$
begin
  delete from atum_private.company_channel_leads
    where company = old.company and channel = old.channel and member = old.member;
  return null;
end $$;
create trigger company_fleet_channel_member_cleanup after update of state,generation,membership_epoch
on atum_private.company_channel_admissions for each row when (old.state = 'active'
  and (new.state <> 'active' or new.generation <> old.generation or new.membership_epoch <> old.membership_epoch))
execute function atum_private.company_fleet_channel_member_cleanup();
create trigger company_fleet_channel_member_deleted after delete on atum_private.company_channel_admissions
for each row execute function atum_private.company_fleet_channel_member_cleanup();

create function atum.company_bot_key_ready(p_company uuid,p_agent uuid) returns boolean
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select exists (select 1 from atum_private.company_funding_policy f
    join atum_private.company_workspaces w on w.principal = f.company
    join atum.principals p on p.id = w.principal
    where f.company = p_company and f.enabled and w.retired_at is null and p.state = 'active')
  and case when exists (select 1 from atum_private.company_bots b where b.agent = p_agent)
    then exists (select 1 from atum_private.company_bots b
      join atum.principals p on p.id = b.agent
      join atum.matrix_executors e on e.id = b.executor and e.owner = b.company and e.agent = b.agent
      where b.company = p_company and b.agent = p_agent and b.state = 'active'
        and p.state = 'active' and e.kind = 'company_bot' and e.state = 'active')
    else atum.company_pilot_key_ready(p_company,p_agent) is true end
$$;

-- Preserve the old shared CoS provider recovery name. Each new fleet bot
-- has its own name, so recovery cannot touch a different bot's key.
create or replace function atum.company_key_recovery_name(p_company uuid,p_agent uuid) returns text
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if not atum.company_bot_key_ready(p_company,p_agent) then raise exception 'matrix_denied'; end if;
  if exists (select 1 from atum_private.company_ai_agents where company = p_company and agent = p_agent) then
    return 'atum-owner-' || p_company::text;
  end if;
  return 'atum-company-' || p_company::text || '-' || p_agent::text;
end $$;
revoke all on function atum.company_key_recovery_name(uuid,uuid) from public, anon, authenticated;

create function atum.invite_guard_company_bots() returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select coalesce(jsonb_object_agg(a.matrix_user,
    jsonb_build_object('mxid',a.matrix_user,'company_id',b.company,
      'audience_tier',b.audience_tier,'public_discoverable',false) order by a.matrix_user), '{}'::jsonb)
  from (
    select company,agent,audience_tier from atum_private.company_bots where state = 'active'
    union all
    select l.company,l.agent,l.audience_tier from atum_private.company_bot_legacy_fleet l where l.state = 'active'
      and not exists (select 1 from atum_private.company_bots b where b.agent = l.agent)
  ) b
  join atum.matrix_agents a on a.principal = b.agent and a.owner = b.company
  join atum.principals p on p.id = b.agent and p.state = 'active'
  join atum.principals org on org.id = b.company and org.state = 'active'
  join atum_private.company_workspaces w on w.principal = b.company and w.retired_at is null
  where a.issuer = 'https://auth.atumplatform.com/'
    and a.matrix_user ~ '^@agent-[0-9a-f]{20}:atumplatform[.]com$'
$$;

revoke all on function
  atum_private.company_fleet_admin(uuid,uuid),
  atum_private.company_bot_projection(atum_private.company_bots),
  atum_private.company_default_cos(uuid,uuid),
  atum_private.company_default_cos_on_create(),
  atum_private.company_bot_profile_valid(jsonb),
  atum_private.company_bot_guard(),
  atum_private.company_bot_retired(),
  atum_private.company_bot_admission_guard(),
  atum_private.company_bot_channel_write(uuid,uuid,uuid,uuid,bigint,boolean),
  atum_private.company_channel_lead_write(uuid,uuid,uuid,uuid,bigint,boolean),
  atum_private.company_fleet_channel_cleanup(),
  atum_private.company_fleet_member_cleanup(),
  atum_private.company_fleet_channel_member_cleanup()
from public, anon, authenticated, service_role;

revoke all on function atum.company_bot_key_ready(uuid,uuid), atum.invite_guard_company_bots()
  from public, anon, authenticated, service_role;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'atum_gateway_billing') then
    grant execute on function atum.company_bot_key_ready(uuid,uuid) to atum_gateway_billing;
  end if;
end $$;
grant execute on function atum.invite_guard_company_bots() to atum_ratelimit_preparer;

revoke all on function atum.company_bot_ensure_default_cos(uuid,uuid), atum.company_bot_list(uuid,uuid),
  atum.company_bot_create(uuid,uuid,jsonb), atum.company_bot_update(uuid,uuid,uuid,bigint,jsonb),
  atum.company_bot_retire(uuid,uuid,uuid,bigint), atum.company_bot_channel_admit(uuid,uuid,uuid,uuid,bigint),
  atum.company_bot_channel_revoke(uuid,uuid,uuid,uuid,bigint), atum.company_channel_lead_set(uuid,uuid,uuid,uuid,bigint),
  atum.company_channel_lead_remove(uuid,uuid,uuid,uuid,bigint), atum.company_effective_tier(uuid,uuid,uuid)
from public, anon, authenticated, service_role;
grant execute on function atum.company_bot_ensure_default_cos(uuid,uuid), atum.company_bot_list(uuid,uuid),
  atum.company_bot_create(uuid,uuid,jsonb), atum.company_bot_update(uuid,uuid,uuid,bigint,jsonb),
  atum.company_bot_retire(uuid,uuid,uuid,bigint), atum.company_bot_channel_admit(uuid,uuid,uuid,uuid,bigint),
  atum.company_bot_channel_revoke(uuid,uuid,uuid,uuid,bigint), atum.company_channel_lead_set(uuid,uuid,uuid,uuid,bigint),
  atum.company_channel_lead_remove(uuid,uuid,uuid,uuid,bigint), atum.company_effective_tier(uuid,uuid,uuid)
to service_role;

notify pgrst, 'reload schema';
commit;
