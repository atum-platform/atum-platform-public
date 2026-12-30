-- 0648: Canonical company bot profile, @*_bot company handles & operator hold,
-- owner-only writers, allowlisted fleet projection, create-with-bot ordering,
-- controller definition head/body read, and revision-ordered reconciliation.
-- REQ-TEAMSPACE-SLACK-UX-NAMED-BOT-01 Wave 1a (P1-platform).
begin;
set local lock_timeout = '10s';

do $guard$
begin
  if to_regclass('atum_private.company_bot_profiles') is not null
    or to_regprocedure('atum.company_bot_profile_write(uuid,uuid,jsonb)') is not null
    or to_regprocedure('atum.company_bot_handle(uuid,uuid,text,uuid)') is not null
    or to_regprocedure('atum.alias_operator_hold_company(text,text,uuid,text,uuid)') is not null
  then
    raise exception '0648 apply refused: already applied or partial 0648 state';
  end if;
  if to_regclass('atum_private.company_ai_agents') is null
    or to_regclass('atum_private.company_bots') is null
    or to_regclass('atum_private.aliases') is null
    or to_regprocedure('atum_private.valid_assistant_definition(jsonb)') is null
    or to_regprocedure('atum.company_ai_profile_write(uuid,uuid,jsonb)') is null
    or to_regprocedure('atum.company_bot_update(uuid,uuid,uuid,bigint,jsonb)') is null
    or to_regprocedure('atum.company_workspace_command_v11(uuid,text,uuid,jsonb)') is null
  then
    raise exception '0648 refused: required predecessors (0105, 0154, 0208, 0248, 0432, 0613) must be applied first';
  end if;
end $guard$;

-- ── 1. Workspace-keyed canonical company bot profile & replay journal ──────────────────
create table atum_private.company_bot_profiles (
  company uuid primary key references atum_private.company_workspaces(principal) on delete cascade,
  display_name text check (display_name is null or char_length(display_name) between 1 and 128),
  desired_handle text check (desired_handle is null or atum_private.alias_normalize(desired_handle) = desired_handle),
  avatar_mxc text check (avatar_mxc is null or (
    char_length(avatar_mxc) <= 1024
    and avatar_mxc ~ '^mxc://[A-Za-z0-9._-]{1,253}(?::[0-9]{1,5})?/[A-Za-z0-9_-]{1,255}$'
  )),
  definition jsonb not null
    default '{"schema_version":1,"soul":"","model_alias":"openai/gpt-6-luna","reasoning":null,"skills":[]}'::jsonb
    check (atum_private.valid_assistant_definition(definition)),
  profile_revision bigint not null default 1 check (profile_revision between 1 and 9007199254740991),
  definition_revision bigint not null default 1 check (definition_revision between 1 and 9007199254740991),
  reconciled_profile_revision bigint not null default 0 check (reconciled_profile_revision >= 0),
  reconciled_agents uuid[] not null default '{}',
  updated_at timestamptz not null default clock_timestamp()
);

create table atum_private.company_bot_profile_requests (
  actor uuid not null references atum.principals(id) on delete cascade,
  request uuid not null,
  company uuid not null,
  operation text not null check (operation in ('profile_write', 'bot_handle', 'workspace_create')),
  input jsonb not null,
  result jsonb not null,
  created_at timestamptz not null default clock_timestamp(),
  primary key (actor, request)
);

alter table atum_private.company_bot_profiles enable row level security;
alter table atum_private.company_bot_profile_requests enable row level security;
revoke all on atum_private.company_bot_profiles, atum_private.company_bot_profile_requests
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

-- Backfill every existing workspace without mutating any legacy stored value.
-- Owner-customized v1.1 display names are preserved verbatim; unnamed workspaces
-- stay NULL so 120-character company names and legacy defaults never fail backfill.
insert into atum_private.company_bot_profiles (
  company, display_name, desired_handle, avatar_mxc, profile_revision, definition_revision
)
select
  w.principal,
  case
    when a.company is not null
      and a.display_name is not null
      and a.display_name <> (w.display_name || ' CoS')
      and a.display_name <> 'Chief of Staff'
      then a.display_name
    when a.company is not null
      and a.display_name is not null
      and exists (
        select 1 from atum_private.company_cos_profile_requests r
        where r.company = w.principal and r.kind = 'company' and r.input ? 'displayName'
      )
      then a.display_name
    else null
  end,
  (select al.handle from atum_private.aliases al
   where a.agent is not null and al.principal = a.agent and al.state = 'assigned'
   limit 1),
  case
    when a.avatar_mxc is not null
      and char_length(a.avatar_mxc) <= 1024
      and a.avatar_mxc ~ '^mxc://[A-Za-z0-9._-]{1,253}(?::[0-9]{1,5})?/[A-Za-z0-9_-]{1,255}$'
      then a.avatar_mxc
    else null
  end,
  coalesce(a.profile_revision, 1),
  1
from atum_private.company_workspaces w
left join atum_private.company_ai_agents a on a.company = w.principal
on conflict (company) do nothing;

-- ── 2. Private helpers (names, homeserver mxc://, deterministic release IDs, holds) ────
create function atum_private.company_bot_release_request(p_tag text, p_request uuid) returns uuid
language sql immutable set search_path = pg_catalog, pg_temp as $$
  select md5(p_tag || ':' || p_request::text)::uuid
$$;

create function atum_private.company_bot_name_accept(p_name text) returns text
language plpgsql immutable set search_path = pg_catalog, pg_temp as $$
declare v text;
begin
  if to_regprocedure('atum_private.assistant_name_accept(text,boolean)') is not null then
    return atum_private.assistant_name_accept(p_name, false);
  end if;
  if p_name is null then raise exception 'assistant_name_invalid' using errcode = '22023'; end if;
  v := normalize(btrim(p_name), NFC);
  if char_length(v) not between 1 and 40
    or v ~ '[[:cntrl:]]'
    or atum.safe_memory_origin_display_name(v, '') is distinct from v
  then
    raise exception 'assistant_name_invalid' using errcode = '22023';
  end if;
  return v;
end $$;

create function atum_private.company_bot_default_name(p_company_name text, p_locale text) returns text
language plpgsql immutable set search_path = pg_catalog, pg_temp as $$
declare
  v_clean text := btrim(coalesce(p_company_name, ''));
  v_candidate text;
begin
  v_candidate := case when p_locale = 'vi'
    then 'Trợ lý ' || v_clean
    else v_clean || ' Assistant'
  end;
  begin
    return atum_private.company_bot_name_accept(v_candidate);
  exception when sqlstate '22023' then
    return case when p_locale = 'vi' then 'Trợ lý' else 'Assistant' end;
  end;
end $$;

create or replace function atum_private.company_cos_name(p_company uuid) returns text
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select coalesce(
    (select p.display_name from atum_private.company_bot_profiles p where p.company = p_company),
    (select atum_private.company_bot_default_name(w.display_name, w.onboarding_locale)
     from atum_private.company_workspaces w where w.principal = p_company)
  )
$$;

-- The 0432 insert trigger also runs when the owner edited the bot before binding.
-- Keep the old non-null storage default separate from the computed public name.
create or replace function atum_private.company_cos_agent_seed() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare bp atum_private.company_bot_profiles;
begin
  select * into strict bp from atum_private.company_bot_profiles where company = new.company for update;
  new.display_name := coalesce(bp.display_name, new.display_name,
    (select display_name || ' CoS' from atum_private.company_workspaces where principal = new.company));
  new.avatar_mxc := bp.avatar_mxc;
  new.profile_revision := bp.profile_revision;
  return new;
end $$;

create function atum_private.company_bot_homeserver(p_company uuid) returns text
language sql stable set search_path = pg_catalog, pg_temp as $$
  select coalesce(
    (select substring(m.matrix_user from '^@[^:]+:(.+)$')
     from atum_private.company_ai_agents a
     join atum.matrix_agents m on m.owner = p_company and m.principal = a.agent
     where a.company = p_company
     limit 1),
    (select substring(h.matrix_user from '^@[^:]+:(.+)$')
     from atum_private.company_workspaces w
     join atum_private.human_matrix_users h
       on h.issuer = w.issuer and h.principal in (w.owner, w.created_by)
     where w.principal = p_company
     order by case when h.principal = w.owner then 0 else 1 end
     limit 1),
    (select substring(r.room from '^![^:]+:(.+)$')
     from atum_private.company_channel_rooms r
     where r.company = p_company and r.room ~ '^![^:]+:.+$'
     limit 1)
  )
$$;

create function atum_private.company_bot_avatar_accept(p_company uuid, p_avatar text) returns text
language plpgsql stable set search_path = pg_catalog, pg_temp as $$
declare
  v_server text;
  v_expected text;
begin
  if p_avatar is null then return null; end if;
  if char_length(p_avatar) > 1024
    or p_avatar !~ '^mxc://[A-Za-z0-9._-]{1,253}(?::[0-9]{1,5})?/[A-Za-z0-9_-]{1,255}$'
  then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;
  v_server := substring(p_avatar from '^mxc://([^/]+)/[^/]+$');
  v_expected := atum_private.company_bot_homeserver(p_company);
  if v_expected is not null and lower(v_server) <> lower(v_expected) then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;
  return p_avatar;
end $$;

create function atum_private.company_bot_release_pending_holds(
  p_company uuid, p_except text, p_actor_principal uuid, p_actor_operator text,
  p_request uuid, p_reason text
) returns void language plpgsql set search_path = pg_catalog, pg_temp as $$
declare
  v_old atum_private.aliases;
  v_version int := atum_private.alias_policy_version();
  v_idx integer := 0;
  v_req uuid;
begin
  for v_old in
    select * from atum_private.aliases
    where state = 'held_unassigned' and holder = p_company and held_until is null
      and handle is distinct from p_except
    order by handle
    for update
  loop
    v_idx := v_idx + 1;
    v_req := atum_private.company_bot_release_request(
      'company-bot-hold-release:' || v_idx::text || ':' || v_old.handle, p_request);
    update atum_private.aliases
      set state = 'available', holder = null, held_until = null,
          policy_version = v_version, updated_at = now()
      where handle = v_old.handle
      returning * into v_old;
    insert into atum_private.alias_events (
      handle, action, from_state, to_state, generation, holder,
      actor_principal, actor_operator, request, reason, policy_version
    ) values (
      v_old.handle, 'release', 'held_unassigned', 'available', v_old.generation, p_company,
      p_actor_principal, p_actor_operator, v_req, p_reason, v_version
    );
  end loop;
end $$;

create function atum_private.company_bot_assign_held_handle(p_company uuid) returns text
language plpgsql set search_path = pg_catalog, pg_temp as $$
declare
  v_agent uuid;
  v_held atum_private.aliases;
  v_existing atum_private.aliases;
  v_version int := atum_private.alias_policy_version();
  v_req uuid;
begin
  select a.agent into v_agent
  from atum_private.company_ai_agents a
  join atum.matrix_agents m on m.owner = p_company and m.principal = a.agent
  join atum.principals p on p.id = a.agent and p.kind = 'agent' and p.state = 'active'
  where a.company = p_company;
  if v_agent is null then return null; end if;

  select * into v_held from atum_private.aliases
  where state = 'held_unassigned' and holder = p_company and held_until is null
  order by updated_at desc, handle
  limit 1
  for update;
  if not found then
    return (select handle from atum_private.aliases where principal = v_agent and state = 'assigned');
  end if;

  if atum_private.alias_refusal(v_held.handle, 'agent', v_version, false) is not null then
    return (select handle from atum_private.aliases where principal = v_agent and state = 'assigned');
  end if;

  perform pg_advisory_xact_lock(hashtextextended('alias-principal:' || v_agent::text, 154));

  select * into v_existing from atum_private.aliases
  where principal = v_agent and state = 'assigned'
  for update;
  if found and v_existing.handle <> v_held.handle then
    v_req := gen_random_uuid();
    update atum_private.aliases
      set state = 'available', principal = null, holder = null, held_until = null,
          policy_version = v_version, updated_at = now()
      where handle = v_existing.handle
      returning * into v_existing;
    insert into atum_private.alias_events (
      handle, action, from_state, to_state, generation, previous_principal,
      actor_operator, request, reason, policy_version
    ) values (
      v_existing.handle, 'release', 'assigned', 'available', v_existing.generation, v_agent,
      'system:company-bot-reconcile', v_req, 'Replaced by held company bot handle', v_version
    );
  end if;

  update atum_private.aliases
    set state = 'assigned', principal = v_agent, holder = null, held_until = null,
        generation = generation + 1, policy_version = v_version, updated_at = now()
    where handle = v_held.handle
    returning * into v_held;
  insert into atum_private.alias_events (
    handle, action, from_state, to_state, generation, principal, holder,
    actor_operator, request, reason, policy_version
  ) values (
    v_held.handle, 'assign', 'held_unassigned', 'assigned', v_held.generation, v_agent, p_company,
    'system:company-bot-reconcile', gen_random_uuid(), 'Assigned held company bot handle after binding', v_version
  );

  update atum_private.company_bot_profiles
    set desired_handle = v_held.handle, updated_at = clock_timestamp()
    where company = p_company;
  return v_held.handle;
end $$;

-- Seed canonical profile row FIRST on workspace insert (alphabetically before
-- company_board_on_create), picking up optional transaction-local create-with-bot values.
create function atum_private.company_bot_profile_on_create() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_name text := nullif(current_setting('atum.create_bot_display_name', true), '');
  v_avatar text := nullif(current_setting('atum.create_bot_avatar_mxc', true), '');
begin
  insert into atum_private.company_bot_profiles (company, display_name, avatar_mxc)
  values (new.principal, v_name, v_avatar)
  on conflict (company) do nothing;
  return null;
end $$;

create trigger a_company_bot_profile_on_create
  after insert on atum_private.company_workspaces
  for each row execute function atum_private.company_bot_profile_on_create();

-- Release any pending pre-binding company hold when a workspace retires.
create function atum_private.company_bot_profile_on_retire() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  perform atum_private.company_bot_release_pending_holds(
    new.principal, null, null, 'system:workspace-retire', gen_random_uuid(),
    'Workspace retired; release pending company bot handle hold'
  );
  update atum_private.company_bot_profiles
    set desired_handle = null, updated_at = clock_timestamp()
    where company = new.principal and desired_handle is not null;
  return null;
end $$;

create trigger company_bot_profile_on_retire
  after update of retired_at on atum_private.company_workspaces
  for each row when (new.retired_at is not null and old.retired_at is null)
  execute function atum_private.company_bot_profile_on_retire();

-- ── 3. Replace #general welcome trigger with C-13 copy (<= 240 chars, no CoS words) ────
create or replace function atum_private.company_onboarding_channel_insert() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  w atum_private.company_workspaces;
  b atum_private.company_boards;
  j atum_private.company_ai_identity_jobs;
  v_card uuid;
  v_body text;
  v_bot text;
  v_company text;
begin
  if new.system_key is distinct from 'default' then return new; end if;
  perform atum_private.company_onboarding_random_channel(new.company);
  select * into w from atum_private.company_workspaces where principal = new.company;
  if w.onboarding_seed_version <> 2 then return new; end if;
  select * into b from atum_private.company_boards where company = new.company;
  select * into j from atum_private.company_ai_identity_jobs where company = new.company;
  v_card := md5('atum.company-board.welcome/2:card:' || new.company::text || ':getting_started')::uuid;
  if b.company is null or j.company is null or not exists (
    select 1 from atum_private.company_board_cards where company = new.company and id = v_card
  ) then raise exception '0368 onboarding seed incomplete'; end if;

  -- C-13: always <= 240 chars even with a 120-char company name; no banned words.
  v_bot := left(atum_private.company_cos_name(new.company), 80);
  if w.onboarding_locale = 'vi' then
    v_company := left(btrim(w.display_name), greatest(1, 240 - 70 - char_length(v_bot)));
    v_body := 'Chào bạn, mình là ' || v_bot || '. Hãy kể ' || v_company || ' làm gì để mình giúp công việc tiến triển.';
  else
    v_company := left(btrim(w.display_name), greatest(1, 240 - 60 - char_length(v_bot)));
    v_body := 'Hi, I’m ' || v_bot || '. Tell me what ' || v_company || ' does and I’ll keep things moving.';
  end if;

  insert into atum_private.company_onboarding_welcomes (
    id, company, channel, board, card, agent, executor, locale, body, transaction_id
  ) values (
    md5('atum.company-welcome/1:' || new.company::text)::uuid, new.company, new.id, b.id, v_card,
    j.agent, j.executor, w.onboarding_locale, v_body,
    'atum-company-welcome-' || md5('atum.company-welcome/1:txn:' || new.company::text)
  ) on conflict (company) do nothing;
  return new;
end $$;

-- ── 4. Replace 0432 views & v1.1 writer (canonical state, owner-only writes) ───────────
create or replace function atum_private.company_ai_view(p_actor uuid, p_company uuid)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  a atum_private.company_ai_agents;
  m atum.matrix_agents;
  bp atum_private.company_bot_profiles;
  can_manage boolean;
  v_name text;
begin
  perform atum_private.company_role_v13(p_actor, p_company);
  select * into a from atum_private.company_ai_agents where company = p_company;
  select * into m from atum.matrix_agents where owner = p_company and principal = a.agent;
  if a.company is null or m.principal is null then
    raise exception 'matrix_unavailable' using errcode = 'PT503';
  end if;
  select * into bp from atum_private.company_bot_profiles where company = p_company;
  select owner = p_actor into can_manage from atum_private.company_workspaces where principal = p_company;
  v_name := atum_private.company_cos_name(p_company);
  return jsonb_build_object(
    'schemaVersion', 1,
    'companyId', p_company,
    'agent', jsonb_build_object('principal', a.agent, 'userId', m.matrix_user, 'displayName', v_name),
    'displayName', v_name,
    'role', 'chief_of_staff',
    'handle', (atum.alias_of(a.agent)->>'handle'),
    'profileRevision', coalesce(bp.profile_revision, a.profile_revision),
    'avatarMxc', case when bp.company is not null then bp.avatar_mxc else a.avatar_mxc end,
    'notes', a.notes,
    'enabled', a.enabled,
    'revision', a.revision,
    'state', atum_private.company_ai_current_state(a),
    'canManage', coalesce(can_manage, false)
  );
end $$;

create or replace function atum.company_ai_profile_read(p_actor uuid, p_company uuid) returns jsonb
language sql security definer set search_path = pg_catalog, pg_temp as $$
  select atum_private.company_ai_view(p_actor, p_company) || jsonb_build_object(
    'canEditProfile', atum_private.company_role_v13(p_actor, p_company) = 'owner'
  )
$$;

create or replace function atum.company_ai_profile_write(p_actor uuid, p_company uuid, p_input jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  prior atum_private.company_cos_profile_requests;
  bp atum_private.company_bot_profiles;
  v_result jsonb;
  v_request uuid;
  v_name text;
  v_avatar text;
  v_new_revision bigint;
  v_name_changed boolean := false;
begin
  if p_input is null or jsonb_typeof(p_input) <> 'object'
    or not p_input ?& array['schemaVersion', 'requestId', 'expectedRevision']
    or exists (select 1 from jsonb_object_keys(p_input) k
               where k not in ('schemaVersion', 'requestId', 'expectedRevision', 'displayName', 'notes', 'avatarMxc'))
    or p_input->'schemaVersion' <> '1'::jsonb
    or not atum_private.json_uuid(p_input->'requestId')
    or atum_private.json_int(p_input->'expectedRevision', 1, 9007199254740990) is null
    or not p_input ?| array['displayName', 'notes', 'avatarMxc']
  then
    raise exception 'matrix_invalid';
  end if;

  -- Lock workspace and enforce current owner BEFORE receipt replay (D7 / §4.2).
  perform 1 from atum_private.company_workspaces where principal = p_company and retired_at is null for update;
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum_private.company_memberships where company = p_company and member = p_actor and state = 'active' for share;
  if not found or atum_private.company_role_v13(p_actor, p_company) <> 'owner' then
    raise exception 'matrix_denied';
  end if;

  v_request := (p_input->>'requestId')::uuid;
  perform pg_advisory_xact_lock(hashtextextended('cos-profile:' || p_actor::text || ':' || v_request::text, 432));
  select * into prior from atum_private.company_cos_profile_requests where actor = p_actor and request = v_request;
  if found then
    if prior.company <> p_company or prior.kind <> 'company' or prior.input <> p_input then
      raise exception 'matrix_request_conflict' using errcode = 'PT409';
    end if;
    return prior.result;
  end if;

  perform 1 from atum_private.company_ai_agents where company = p_company for update;
  if not found then raise exception 'matrix_unavailable' using errcode = 'PT503'; end if;

  insert into atum_private.company_bot_profiles (company) values (p_company) on conflict (company) do nothing;
  select * into bp from atum_private.company_bot_profiles where company = p_company for update;
  if bp.profile_revision <> (p_input->>'expectedRevision')::bigint then
    raise exception 'matrix_request_conflict' using errcode = 'PT409';
  end if;

  if p_input ? 'displayName' then
    if jsonb_typeof(p_input->'displayName') <> 'string' then raise exception 'matrix_invalid'; end if;
    v_name := atum_private.company_cos_name_accept(p_input->>'displayName');
    v_name_changed := v_name is distinct from bp.display_name;
  end if;
  if p_input ? 'notes' and (jsonb_typeof(p_input->'notes') <> 'string' or char_length(p_input->>'notes') > 16000) then
    raise exception 'matrix_invalid';
  end if;
  if p_input ? 'avatarMxc' then
    if p_input->'avatarMxc' <> 'null'::jsonb and jsonb_typeof(p_input->'avatarMxc') <> 'string' then
      raise exception 'matrix_invalid';
    end if;
    begin
      v_avatar := atum_private.company_bot_avatar_accept(
        p_company,
        case when p_input->'avatarMxc' = 'null'::jsonb then null else p_input->>'avatarMxc' end
      );
    exception when sqlstate '22023' then
      raise exception 'matrix_invalid';
    end;
  end if;

  v_new_revision := bp.profile_revision + 1;
  update atum_private.company_bot_profiles set
    display_name = case when p_input ? 'displayName' then v_name else display_name end,
    avatar_mxc = case when p_input ? 'avatarMxc' then v_avatar else avatar_mxc end,
    profile_revision = v_new_revision,
    definition_revision = definition_revision + case when v_name_changed then 1 else 0 end,
    updated_at = clock_timestamp()
  where company = p_company;

  -- Mirror onto company_ai_agents; NEVER alter legacy display_name while unnamed.
  update atum_private.company_ai_agents set
    display_name = case when p_input ? 'displayName' then v_name else display_name end,
    notes = case when p_input ? 'notes' then p_input->>'notes' else notes end,
    avatar_mxc = case when p_input ? 'avatarMxc' then v_avatar else avatar_mxc end,
    profile_revision = v_new_revision
  where company = p_company;

  v_result := atum.company_ai_profile_read(p_actor, p_company);
  insert into atum_private.company_cos_profile_requests values (p_actor, v_request, p_company, 'company', null, p_input, v_result);
  return v_result;
end $$;

create or replace function atum.company_private_cos_profile_read(p_actor uuid, p_company uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  p atum_private.company_private_cos_pairs;
  a atum_private.company_ai_agents;
  bp atum_private.company_bot_profiles;
  agent_id uuid;
begin
  perform atum_private.company_role_v13(p_actor, p_company);
  select * into p from atum_private.company_private_cos_pairs
  where company = p_company and member = p_actor and state in ('uncreated', 'preparing', 'ready');
  if not found then raise exception 'matrix_denied'; end if;
  select * into a from atum_private.company_ai_agents where company = p_company;
  select * into bp from atum_private.company_bot_profiles where company = p_company;
  select agent into agent_id from atum_private.company_private_cos_identity_jobs
  where membership_incarnation = p.membership_incarnation;
  -- Per-member name_override stays stored but is never projected as the bot's name (§1.2, §4.2).
  return jsonb_build_object(
    'schemaVersion', 1,
    'pair', atum_private.company_private_cos_pair_json(p),
    'displayName', atum_private.company_cos_name(p_company),
    'role', 'chief_of_staff',
    'handle', coalesce((atum.alias_of(a.agent)->>'handle'), (atum.alias_of(agent_id)->>'handle')),
    'profileRevision', p.profile_revision,
    'nameInherited', p.name_override is null,
    'avatarMxc', case when bp.company is not null then bp.avatar_mxc else a.avatar_mxc end,
    'notes', coalesce(a.notes, ''),
    'memberNotes', p.member_notes
  );
end $$;

create or replace function atum.company_private_cos_identity_plan(
  p_controller uuid, p_credential_digest text, p_executor uuid, p_input jsonb
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare j atum_private.company_private_cos_identity_jobs;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input, array['schemaVersion', 'membershipIncarnation'])
    or p_input->>'schemaVersion' <> '1' or not atum_private.json_uuid(p_input->'membershipIncarnation')
    or not atum_private.cloud_controller_current(p_controller, p_credential_digest)
  then raise exception 'matrix_invalid'; end if;
  select * into j from atum_private.company_private_cos_identity_jobs
  where executor = p_executor and controller = p_controller
    and membership_incarnation = (p_input->>'membershipIncarnation')::uuid
  for update;
  if not found or j.state = 'retired' then raise exception 'matrix_denied'; end if;
  return jsonb_build_object(
    'schemaVersion', 1,
    'membershipIncarnation', j.membership_incarnation,
    'executorId', j.executor,
    'agentPrincipal', j.agent,
    'homeId', j.home,
    'username', j.username,
    'displayName', atum_private.company_cos_name(j.company),
    'state', case when j.state = 'desired' then 'provision' when j.state = 'attention' then 'recover' else 'existing' end,
    '_issuer', j.issuer,
    '_masUser', j.mas_user,
    '_matrixUser', j.matrix_user
  );
end $$;

-- ── 5. Replace 0613 fleet projection & narrow canonical-bot mutations (§4.2) ───────────
create or replace function atum_private.company_bot_projection(b atum_private.company_bots) returns jsonb
language sql stable set search_path = pg_catalog, pg_temp as $$
  select case
    when b.is_default_cos then jsonb_build_object(
      'id', b.id,
      'company', b.company,
      'agent', b.agent,
      'bot_kind', b.bot_kind,
      'audience_tier', b.audience_tier,
      'is_default_cos', b.is_default_cos,
      'display_name', atum_private.company_cos_name(b.company),
      'role_title', b.role_title,
      'avatar_url', (select p.avatar_mxc from atum_private.company_bot_profiles p where p.company = b.company),
      'handle', coalesce(
        (select (atum.alias_of(a.agent)->>'handle') from atum_private.company_ai_agents a where a.company = b.company),
        (select p.desired_handle from atum_private.company_bot_profiles p where p.company = b.company)
      ),
      'state', b.state,
      'revision', b.revision,
      'channels', coalesce((
        select jsonb_agg(jsonb_build_object('channel', a.channel, 'active', a.active, 'revision', a.revision) order by a.channel)
        from atum_private.company_bot_channel_admissions a
        where a.company = b.company and a.bot = b.id
      ), '[]'::jsonb)
    )
    else to_jsonb(b) - 'created_by' || jsonb_build_object(
      'avatar_url', case b.avatar_mode when 'company_logo' then w.avatar_uri else b.avatar_url end,
      'channels', coalesce((
        select jsonb_agg(jsonb_build_object('channel', a.channel, 'active', a.active, 'revision', a.revision) order by a.channel)
        from atum_private.company_bot_channel_admissions a
        where a.company = b.company and a.bot = b.id
      ), '[]'::jsonb)
    )
  end
  from atum_private.company_workspaces w where w.principal = b.company
$$;

create or replace function atum.company_bot_ensure_default_cos(p_actor uuid, p_company uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  perform atum_private.company_fleet_admin(p_actor, p_company);
  if atum_private.company_role_v13(p_actor, p_company) <> 'owner' then
    raise exception 'matrix_denied';
  end if;
  return atum_private.company_bot_projection(atum_private.company_default_cos(p_company, p_actor));
end $$;

create or replace function atum.company_bot_create(p_actor uuid, p_company uuid, p_input jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare cap integer; new_agent uuid; b atum_private.company_bots;
begin
  cap := atum_private.company_fleet_admin(p_actor, p_company);
  if not atum_private.company_bot_profile_valid(p_input)
    or not p_input ?& array['botKind', 'audienceTier', 'displayName', 'roleTitle']
    or p_input ? 'state'
    or p_input->>'botKind' = 'cos'
  then raise exception 'matrix_invalid'; end if;
  if (select count(*) from (
    select agent from atum_private.company_bots where company = p_company and state <> 'retired'
    union
    select l.agent from atum_private.company_bot_legacy_fleet l where l.company = p_company and l.state <> 'retired'
      and not exists (select 1 from atum_private.company_bots stored where stored.agent = l.agent)
  ) fleet) >= cap then raise exception 'fleet_cap_reached' using errcode = 'PT409'; end if;
  insert into atum.principals(kind) values ('agent') returning id into new_agent;
  insert into atum_private.company_bots(
    company, agent, bot_kind, audience_tier, display_name, role_title,
    avatar_mode, avatar_url, handle, model_alias, soul_md, public_bio, created_by
  ) values (
    p_company, new_agent, p_input->>'botKind', p_input->>'audienceTier', p_input->>'displayName', p_input->>'roleTitle',
    coalesce(p_input->>'avatarMode', 'company_logo'), p_input->>'avatarUrl', p_input->>'handle',
    coalesce(p_input->>'modelAlias', 'openai/gpt-6-luna'), coalesce(p_input->>'soulMd', ''), p_input->>'publicBio', p_actor
  ) returning * into b;
  return atum_private.company_bot_projection(b);
exception
  when check_violation or not_null_violation then raise exception 'matrix_invalid';
  when unique_violation then raise exception 'fleet_conflict' using errcode = 'PT409';
end $$;

create or replace function atum.company_bot_update(
  p_actor uuid, p_company uuid, p_bot uuid, p_expected_revision bigint, p_input jsonb
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare b atum_private.company_bots;
begin
  perform atum_private.company_fleet_admin(p_actor, p_company);
  if not atum_private.company_bot_profile_valid(p_input) or p_input = '{}'::jsonb
    or p_input ?| array['botKind', 'audienceTier']
    or (p_input ? 'state' and p_input->>'state' not in ('active', 'paused'))
  then raise exception 'matrix_invalid'; end if;
  select * into b from atum_private.company_bots where company = p_company and id = p_bot for update;
  if not found then raise exception 'matrix_not_found'; end if;
  if b.is_default_cos then
    if p_input ?| array['displayName', 'roleTitle', 'avatarMode', 'avatarUrl', 'handle', 'modelAlias', 'soulMd', 'publicBio'] then
      raise exception 'matrix_invalid';
    end if;
    if atum_private.company_role_v13(p_actor, p_company) <> 'owner' then
      raise exception 'matrix_denied';
    end if;
  end if;
  if b.revision is distinct from p_expected_revision or b.state = 'retired' then
    raise exception 'fleet_conflict' using errcode = 'PT409';
  end if;
  if p_input->>'state' = 'active' then
    perform 1 from atum.matrix_executors where id = b.executor and state = 'active' for share;
    if not found or b.state <> 'paused' then
      raise exception 'fleet_conflict' using errcode = 'PT409';
    end if;
  end if;
  update atum_private.company_bots set
    display_name = coalesce(p_input->>'displayName', b.display_name),
    role_title = coalesce(p_input->>'roleTitle', b.role_title),
    avatar_mode = coalesce(p_input->>'avatarMode', b.avatar_mode),
    avatar_url = case when p_input->>'avatarMode' = 'company_logo' then null
      when p_input ? 'avatarUrl' then p_input->>'avatarUrl' else b.avatar_url end,
    handle = case when p_input ? 'handle' then p_input->>'handle' else b.handle end,
    model_alias = coalesce(p_input->>'modelAlias', b.model_alias),
    soul_md = coalesce(p_input->>'soulMd', b.soul_md),
    public_bio = case when p_input ? 'publicBio' then p_input->>'publicBio' else b.public_bio end,
    state = coalesce(p_input->>'state', b.state),
    revision = b.revision + 1
  where id = b.id returning * into b;
  return atum_private.company_bot_projection(b);
exception
  when check_violation then raise exception 'matrix_invalid';
  when unique_violation then raise exception 'fleet_conflict' using errcode = 'PT409';
end $$;

create or replace function atum.company_bot_retire(
  p_actor uuid, p_company uuid, p_bot uuid, p_expected_revision bigint
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare b atum_private.company_bots;
begin
  perform atum_private.company_fleet_admin(p_actor, p_company);
  select * into b from atum_private.company_bots where company = p_company and id = p_bot for update;
  if not found then raise exception 'matrix_not_found'; end if;
  if b.is_default_cos and atum_private.company_role_v13(p_actor, p_company) <> 'owner' then
    raise exception 'matrix_denied';
  end if;
  if b.revision is distinct from p_expected_revision or b.state = 'retired' or b.is_default_cos then
    raise exception 'fleet_conflict' using errcode = 'PT409';
  end if;
  update atum_private.company_bots set
    state = 'retired', retired_at = clock_timestamp(), revision = b.revision + 1
  where id = b.id returning * into b;
  return atum_private.company_bot_projection(b);
end $$;

-- ── 6. Canonical company bot profile read & write RPCs ─────────────────────────────────
create function atum.company_bot_profile_read(p_actor uuid, p_company uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_role text;
  bp atum_private.company_bot_profiles;
  a atum_private.company_ai_agents;
  m atum.matrix_agents;
  v_bound_handle text;
  v_pending_handle text;
  v_handle text;
  v_handle_state text;
  v_result jsonb;
begin
  if p_actor is null or p_company is null then raise exception 'matrix_invalid'; end if;
  perform 1 from atum_private.company_workspaces where principal = p_company and retired_at is null;
  if not found then raise exception 'matrix_denied'; end if;
  v_role := atum_private.company_role_v13(p_actor, p_company);

  select * into bp from atum_private.company_bot_profiles where company = p_company;
  if not found then
    insert into atum_private.company_bot_profiles (company) values (p_company)
    on conflict (company) do nothing;
    select * into bp from atum_private.company_bot_profiles where company = p_company;
  end if;

  select * into a from atum_private.company_ai_agents where company = p_company;
  if a.agent is not null then
    select * into m from atum.matrix_agents where owner = p_company and principal = a.agent;
    v_bound_handle := atum.alias_of(a.agent)->>'handle';
  end if;
  if v_bound_handle is null then
    select handle into v_pending_handle from atum_private.aliases
    where state = 'held_unassigned' and holder = p_company and held_until is null
    order by updated_at desc, handle limit 1;
  end if;
  v_handle := coalesce(v_bound_handle, v_pending_handle);
  v_handle_state := case
    when v_bound_handle is not null then 'assigned'
    when v_pending_handle is not null then 'pending'
    else 'unset'
  end;

  v_result := jsonb_build_object(
    'schemaVersion', 1,
    'companyId', p_company,
    'displayName', atum_private.company_cos_name(p_company),
    'customDisplayName', bp.display_name,
    'isNamed', bp.display_name is not null,
    'handle', v_handle,
    'handleState', v_handle_state,
    'avatarMxc', bp.avatar_mxc,
    'modelAlias', bp.definition->>'model_alias',
    'profileRevision', bp.profile_revision,
    'definitionRevision', bp.definition_revision,
    'canEdit', v_role = 'owner',
    'enabled', coalesce(a.enabled, true),
    'agentState', case when a.company is not null then atum_private.company_ai_current_state(a) else 'not_provisioned' end,
    'agentUserId', m.matrix_user
  );
  if v_role = 'owner' then
    v_result := v_result || jsonb_build_object('definition', bp.definition);
  end if;
  return v_result;
end $$;

create function atum.company_bot_profile_write(p_actor uuid, p_company uuid, p_input jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  prior atum_private.company_bot_profile_requests;
  bp atum_private.company_bot_profiles;
  v_request uuid;
  v_expected_profile bigint;
  v_expected_def bigint;
  v_name text;
  v_avatar text;
  v_def jsonb;
  v_new_name text;
  v_new_avatar text;
  v_new_def jsonb;
  v_def_changed boolean;
  v_new_profile_rev bigint;
  v_result jsonb;
begin
  if p_actor is null or p_company is null or p_input is null or jsonb_typeof(p_input) <> 'object'
    or not p_input ?& array['schemaVersion', 'requestId', 'expectedProfileRevision']
    or exists (select 1 from jsonb_object_keys(p_input) k
               where k not in ('schemaVersion', 'requestId', 'expectedProfileRevision',
                               'expectedDefinitionRevision', 'displayName', 'avatarMxc', 'definition'))
    or p_input->'schemaVersion' <> '1'::jsonb
    or not atum_private.json_uuid(p_input->'requestId')
    or atum_private.json_int(p_input->'expectedProfileRevision', 1, 9007199254740990) is null
    or not p_input ?| array['displayName', 'avatarMxc', 'definition']
  then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  if p_input ? 'expectedDefinitionRevision' then
    v_expected_def := atum_private.json_int(p_input->'expectedDefinitionRevision', 1, 9007199254740990);
    if v_expected_def is null then raise exception 'matrix_invalid' using errcode = '22023'; end if;
  end if;

  -- Lock workspace row and check current owner BEFORE receipt replay (§4.2).
  perform 1 from atum_private.company_workspaces where principal = p_company and retired_at is null for update;
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum_private.company_memberships where company = p_company and member = p_actor and state = 'active' for share;
  if not found or atum_private.company_role_v13(p_actor, p_company) <> 'owner' then
    raise exception 'matrix_denied';
  end if;

  v_request := (p_input->>'requestId')::uuid;
  v_expected_profile := (p_input->>'expectedProfileRevision')::bigint;
  perform pg_advisory_xact_lock(hashtextextended('company-bot-profile:' || p_actor::text || ':' || v_request::text, 648));

  select * into prior from atum_private.company_bot_profile_requests where actor = p_actor and request = v_request;
  if found then
    if prior.company <> p_company or prior.operation <> 'profile_write' or prior.input <> p_input then
      raise exception 'matrix_request_conflict' using errcode = 'PT409';
    end if;
    return prior.result;
  end if;

  insert into atum_private.company_bot_profiles (company) values (p_company) on conflict (company) do nothing;
  select * into bp from atum_private.company_bot_profiles where company = p_company for update;

  if p_input ? 'displayName' then
    if jsonb_typeof(p_input->'displayName') <> 'string' then
      raise exception 'matrix_invalid' using errcode = '22023';
    end if;
    v_name := atum_private.company_bot_name_accept(p_input->>'displayName');
  end if;

  if p_input ? 'avatarMxc' then
    if p_input->'avatarMxc' <> 'null'::jsonb and jsonb_typeof(p_input->'avatarMxc') <> 'string' then
      raise exception 'matrix_invalid' using errcode = '22023';
    end if;
    v_avatar := atum_private.company_bot_avatar_accept(
      p_company,
      case when p_input->'avatarMxc' = 'null'::jsonb then null else p_input->>'avatarMxc' end
    );
  end if;

  if p_input ? 'definition' then
    v_def := p_input->'definition';
    if not atum_private.valid_assistant_definition(v_def) then
      raise exception 'matrix_invalid' using errcode = '22023';
    end if;
  end if;

  v_new_name := case when p_input ? 'displayName' then v_name else bp.display_name end;
  v_new_avatar := case when p_input ? 'avatarMxc' then v_avatar else bp.avatar_mxc end;
  v_new_def := case when p_input ? 'definition' then v_def else bp.definition end;

  -- Idempotent re-apply (0449 semantics): if the exact target state is already persisted at
  -- expectedProfileRevision or expectedProfileRevision + 1, return without advancing revisions.
  if bp.profile_revision in (v_expected_profile, v_expected_profile + 1)
    and (v_expected_def is null or bp.definition_revision in (v_expected_def, v_expected_def + 1))
    and bp.display_name is not distinct from v_new_name
    and bp.avatar_mxc is not distinct from v_new_avatar
    and bp.definition = v_new_def
  then
    v_result := atum.company_bot_profile_read(p_actor, p_company);
    insert into atum_private.company_bot_profile_requests (actor, request, company, operation, input, result)
    values (p_actor, v_request, p_company, 'profile_write', p_input, v_result);
    return v_result;
  end if;

  if bp.profile_revision <> v_expected_profile
    or (v_expected_def is not null and bp.definition_revision <> v_expected_def)
  then
    raise exception 'revision_conflict' using errcode = 'PT409';
  end if;

  v_def_changed := (v_new_name is distinct from bp.display_name) or (v_new_def is distinct from bp.definition);
  v_new_profile_rev := bp.profile_revision + 1;

  update atum_private.company_bot_profiles set
    display_name = v_new_name,
    avatar_mxc = v_new_avatar,
    definition = v_new_def,
    profile_revision = v_new_profile_rev,
    definition_revision = definition_revision + case when v_def_changed then 1 else 0 end,
    updated_at = clock_timestamp()
  where company = p_company;

  -- Mirror onto company_ai_agents if present; NEVER overwrite legacy display_name when unnamed.
  update atum_private.company_ai_agents set
    display_name = case when p_input ? 'displayName' then v_new_name else display_name end,
    avatar_mxc = case when p_input ? 'avatarMxc' then v_new_avatar else avatar_mxc end,
    profile_revision = v_new_profile_rev
  where company = p_company;

  v_result := atum.company_bot_profile_read(p_actor, p_company);
  insert into atum_private.company_bot_profile_requests (actor, request, company, operation, input, result)
  values (p_actor, v_request, p_company, 'profile_write', p_input, v_result);
  return v_result;
end $$;

-- ── 7. Company bot handles & operator company hold (§4.3) ──────────────────────────────
create function atum.alias_operator_hold_company(
  p_operator text, p_handle text, p_company uuid, p_reason text, p_request uuid
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  h text := atum_private.alias_normalize(p_handle);
  v_version int := atum_private.alias_policy_version();
  v_refusal text;
  v_replay jsonb;
  v_from text;
  a atum_private.aliases;
begin
  perform atum_private.alias_valid_operator(p_operator, p_reason, p_request);
  perform atum_private.alias_request_lock(p_operator, p_request);
  if h is null or p_company is null then raise exception 'alias_invalid' using errcode = '22023'; end if;

  v_refusal := atum_private.alias_refusal(h, 'agent', v_version, false);
  if v_refusal is not null then
    raise exception '%', v_refusal using errcode = case when v_refusal = 'alias_reserved' then 'PT409' else '22023' end;
  end if;

  perform 1 from atum_private.company_workspaces where principal = p_company and retired_at is null for update;
  if not found then raise exception 'alias_denied' using errcode = '42501'; end if;
  perform 1 from atum.principals where id = p_company and kind = 'organization' and state = 'active' for share;
  if not found then raise exception 'alias_denied' using errcode = '42501'; end if;

  a := atum_private.alias_lock(h);
  v_replay := atum_private.alias_replay(null, p_operator, p_request, 'hold', h, p_company);
  if v_replay is not null then return v_replay; end if;

  if a.state not in ('available', 'reserved') then
    raise exception 'alias_unavailable' using errcode = 'PT409';
  end if;

  -- Single pending pre-binding hold per company (§4.3).
  perform atum_private.company_bot_release_pending_holds(
    p_company, h, null, p_operator, p_request, 'Replaced pending company bot handle hold'
  );

  v_from := a.state;
  update atum_private.aliases
    set state = 'held_unassigned', holder = p_company, held_until = null,
        policy_version = v_version, updated_at = now()
    where handle = h
    returning * into a;
  insert into atum_private.alias_events (
    handle, action, from_state, to_state, generation, holder,
    actor_operator, request, reason, policy_version
  ) values (
    h, 'hold', v_from, 'held_unassigned', a.generation, p_company,
    p_operator, p_request, p_reason, v_version
  );

  insert into atum_private.company_bot_profiles (company, desired_handle)
    values (p_company, h)
    on conflict (company) do update set desired_handle = h, updated_at = clock_timestamp();
  return atum_private.alias_result(a);
end $$;

create function atum.company_bot_handle_check(p_actor uuid, p_company uuid, p_handle text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  h text := atum_private.alias_normalize(p_handle);
  v_refusal text;
  a atum_private.aliases;
begin
  if p_actor is null or p_company is null then raise exception 'matrix_invalid'; end if;
  perform 1 from atum_private.company_workspaces where principal = p_company and retired_at is null;
  if not found or atum_private.company_role_v13(p_actor, p_company) <> 'owner' then
    raise exception 'matrix_denied';
  end if;
  if h is null then
    return jsonb_build_object('schemaVersion', 1, 'handle', null, 'available', false, 'code', 'alias_invalid');
  end if;
  v_refusal := atum_private.alias_refusal(h, 'agent', atum_private.alias_policy_version(), false);
  if v_refusal is null then
    select * into a from atum_private.aliases where handle = h;
    if found and not atum_private.alias_open_to(a, p_company) then
      v_refusal := 'alias_unavailable';
    end if;
  end if;
  return jsonb_build_object('schemaVersion', 1, 'handle', h, 'available', v_refusal is null, 'code', v_refusal);
end $$;

create function atum.company_bot_handle(
  p_actor uuid, p_company uuid, p_handle text, p_request uuid
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  h text := atum_private.alias_normalize(p_handle);
  v_version int := atum_private.alias_policy_version();
  v_refusal text;
  v_agent uuid;
  v_from text;
  v_holder uuid;
  v_last timestamptz;
  v_release_req uuid;
  v_prev_handle text;
  v_profile_rev bigint;
  a atum_private.aliases;
  o atum_private.aliases;
  prior atum_private.company_bot_profile_requests;
  v_input jsonb;
  v_result jsonb;
begin
  if h is null or p_actor is null or p_company is null or p_request is null then
    raise exception 'alias_invalid' using errcode = '22023';
  end if;

  perform atum_private.alias_request_lock(p_actor::text, p_request);
  perform 1 from atum.principals where id = p_actor and kind = 'human' and state = 'active' for share;
  if not found then raise exception 'alias_denied' using errcode = '42501'; end if;

  -- Lock workspace and check current owner BEFORE receipt replay (§4.2, §4.3).
  perform 1 from atum_private.company_workspaces where principal = p_company and retired_at is null for update;
  if not found then raise exception 'alias_denied' using errcode = '42501'; end if;
  begin
    if atum_private.company_role_v13(p_actor, p_company) <> 'owner' then
      raise exception 'alias_denied' using errcode = '42501';
    end if;
  exception when sqlstate 'P0001' then
    raise exception 'alias_denied' using errcode = '42501';
  end;

  if (select approved_at from atum_private.alias_policy_versions where version = v_version) is null then
    raise exception 'alias_claims_closed' using errcode = '42501';
  end if;

  v_input := jsonb_build_object('handle', h);
  select * into prior from atum_private.company_bot_profile_requests where actor = p_actor and request = p_request;
  if found then
    if prior.company <> p_company or prior.operation <> 'bot_handle' or prior.input <> v_input then
      raise exception 'alias_request_conflict' using errcode = 'PT409';
    end if;
    return jsonb_set(prior.result, '{replayed}', 'true'::jsonb);
  end if;
  if exists (select 1 from atum_private.alias_events where actor_principal = p_actor and request = p_request) then
    raise exception 'alias_request_conflict' using errcode = 'PT409';
  end if;

  v_refusal := atum_private.alias_refusal(h, 'agent', v_version, false);
  if v_refusal is not null then
    raise exception '%', v_refusal using errcode = case when v_refusal = 'alias_reserved' then 'PT409' else '22023' end;
  end if;

  -- Target bound workspace agent derived in SQL, never caller-supplied.
  select ca.agent into v_agent
  from atum_private.company_ai_agents ca
  join atum.matrix_agents m on m.owner = p_company and m.principal = ca.agent
  join atum.principals p on p.id = ca.agent and p.kind = 'agent' and p.state = 'active'
  where ca.company = p_company;

  a := atum_private.alias_lock(h);
  if v_agent is not null and a.state = 'assigned' and a.principal = v_agent then
    raise exception 'alias_rename_same' using errcode = '22023';
  end if;
  if not atum_private.alias_open_to(a, p_company) then
    raise exception 'alias_unavailable' using errcode = 'PT409';
  end if;

  insert into atum_private.company_bot_profiles (company) values (p_company) on conflict (company) do nothing;
  perform 1 from atum_private.company_bot_profiles where company = p_company for update;

  if v_agent is not null then
    perform pg_advisory_xact_lock(hashtextextended('alias-principal:' || v_agent::text, 154));
    select * into o from atum_private.aliases where principal = v_agent and state = 'assigned' for update;

    if found then
      if o.handle = h then raise exception 'alias_rename_same' using errcode = '22023'; end if;
      -- 30-day voluntary cooldown counts only actor-initiated renames (0208:249-253).
      select max(created_at) into v_last from atum_private.alias_events
      where action = 'rename' and principal = v_agent and to_state = 'assigned' and actor_principal is not null;
      if v_last > now() - interval '30 days' then
        raise exception 'alias_rename_too_soon' using errcode = 'PT429',
          detail = greatest(1, ceil(extract(epoch from (v_last + interval '30 days' - now()))))::bigint::text;
      end if;

      v_prev_handle := o.handle;
      v_release_req := atum_private.company_bot_release_request('company-bot-rename-release', p_request);
      update atum_private.aliases
        set state = 'held_unassigned', principal = null, holder = p_company,
            held_until = now() + interval '30 days', updated_at = now()
        where handle = o.handle;
      insert into atum_private.alias_events (
        handle, action, from_state, to_state, generation, previous_principal,
        holder, actor_principal, request, policy_version
      ) values (
        o.handle, 'rename', 'assigned', 'held_unassigned', o.generation, v_agent,
        p_company, p_actor, v_release_req, v_version
      );
    end if;

    perform atum_private.company_bot_release_pending_holds(
      p_company, h, p_actor, null, p_request, 'Released pending company bot handle hold on assignment'
    );

    v_from := a.state;
    v_holder := a.holder;
    update atum_private.aliases
      set state = 'assigned', principal = v_agent, holder = null, held_until = null,
          generation = generation + 1, policy_version = v_version, updated_at = now()
      where handle = h
      returning * into a;
    insert into atum_private.alias_events (
      handle, action, from_state, to_state, generation, principal,
      holder, actor_principal, request, policy_version
    ) values (
      h, case when v_prev_handle is not null then 'rename' else 'claim' end,
      v_from, 'assigned', a.generation, v_agent, v_holder, p_actor, p_request, v_version
    );
  else
    -- No bound agent yet: maintain at most ONE pending company hold.
    perform atum_private.company_bot_release_pending_holds(
      p_company, h, p_actor, null, p_request, 'Replaced pending company bot handle hold'
    );
    if not (a.state = 'held_unassigned' and a.holder = p_company and a.held_until is null) then
      v_from := a.state;
      update atum_private.aliases
        set state = 'held_unassigned', holder = p_company, held_until = null,
            policy_version = v_version, updated_at = now()
        where handle = h
        returning * into a;
      insert into atum_private.alias_events (
        handle, action, from_state, to_state, generation, holder,
        actor_principal, request, policy_version
      ) values (
        h, 'hold', v_from, 'held_unassigned', a.generation, p_company,
        p_actor, p_request, v_version
      );
    end if;
  end if;

  update atum_private.company_bot_profiles
    set desired_handle = h, profile_revision = profile_revision + 1, updated_at = clock_timestamp()
    where company = p_company
    returning profile_revision into v_profile_rev;
  update atum_private.company_ai_agents
    set profile_revision = v_profile_rev
    where company = p_company;

  v_result := jsonb_build_object(
    'schemaVersion', 1,
    'handle', a.handle,
    'state', a.state,
    'principal', a.principal,
    'generation', a.generation,
    'previous', v_prev_handle,
    'profileRevision', v_profile_rev,
    'replayed', false
  );
  insert into atum_private.company_bot_profile_requests (actor, request, company, operation, input, result)
  values (p_actor, p_request, p_company, 'bot_handle', v_input, v_result);
  return v_result;
end $$;

-- ── 8. Create-with-bot workspace RPC (atum.company-workspace/1.12, §4.1) ───────────────
create function atum.company_workspace_create_v12(p_actor uuid, p_input jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_issuer text;
  v_request uuid;
  v_name text;
  v_bot jsonb;
  v_bot_name text;
  v_bot_avatar text;
  v_bot_handle text;
  v_handle_status text := 'unset';
  v_held_handle text;
  v_prior atum_private.company_requests;
  v_bot_prior atum_private.company_bot_profile_requests;
  v_company uuid;
  v_version int := atum_private.alias_policy_version();
  v_hold_req uuid;
  a atum_private.aliases;
  bp atum_private.company_bot_profiles;
  v_bot_result jsonb;
begin
  if p_actor is null or p_input is null or jsonb_typeof(p_input) <> 'object'
    or octet_length(p_input::text) > 4096
    or not p_input ?& array['requestId', 'displayName']
    or exists (select 1 from jsonb_object_keys(p_input) k where k not in ('requestId', 'displayName', 'bot'))
    or not atum_private.json_uuid(p_input->'requestId')
    or jsonb_typeof(p_input->'displayName') <> 'string'
  then
    raise exception 'matrix_invalid';
  end if;

  v_issuer := atum_private.company_actor(p_actor);
  v_request := (p_input->>'requestId')::uuid;
  v_name := btrim(p_input->>'displayName');
  if length(v_name) not between 1 and 120 or v_name ~ '[[:cntrl:]]' then
    raise exception 'matrix_invalid';
  end if;

  if p_input ? 'bot' then
    v_bot := p_input->'bot';
    if jsonb_typeof(v_bot) <> 'object'
      or exists (select 1 from jsonb_object_keys(v_bot) k where k not in ('displayName', 'handle', 'avatarMxc'))
    then
      raise exception 'matrix_invalid';
    end if;
    if v_bot ? 'displayName' then
      if jsonb_typeof(v_bot->'displayName') <> 'string' then raise exception 'matrix_invalid'; end if;
      v_bot_name := atum_private.company_bot_name_accept(v_bot->>'displayName');
    end if;
    if v_bot ? 'handle' then
      if jsonb_typeof(v_bot->'handle') <> 'string' then raise exception 'matrix_invalid'; end if;
      v_bot_handle := atum_private.alias_normalize(v_bot->>'handle');
      if v_bot_handle is null or v_bot_handle !~ '_bot$' then raise exception 'matrix_invalid'; end if;
    end if;
    if v_bot ? 'avatarMxc' and v_bot->'avatarMxc' <> 'null'::jsonb then
      if jsonb_typeof(v_bot->'avatarMxc') <> 'string' then raise exception 'matrix_invalid'; end if;
      v_bot_avatar := v_bot->>'avatarMxc';
      if char_length(v_bot_avatar) > 1024
        or v_bot_avatar !~ '^mxc://[A-Za-z0-9._-]{1,253}(?::[0-9]{1,5})?/[A-Za-z0-9_-]{1,255}$'
      then
        raise exception 'matrix_invalid';
      end if;
    end if;
  end if;

  perform pg_advisory_xact_lock(hashtextextended('company-membership-cap', 164));
  perform pg_advisory_xact_lock(hashtextextended('company-actor:' || p_actor::text, 164));

  select * into v_prior from atum_private.company_requests where actor = p_actor and request = v_request;
  if found then
    if (v_prior.operation, v_prior.requested_company, v_prior.input) is distinct from ('create', null, p_input) then
      raise exception 'matrix_request_conflict' using errcode = 'PT409';
    end if;
    select * into v_bot_prior from atum_private.company_bot_profile_requests
    where actor = p_actor and request = v_request and operation = 'workspace_create';
    if not found then raise exception 'matrix_request_conflict' using errcode = 'PT409'; end if;
    return atum_private.company_snapshot_v11(p_actor, v_prior.result_company)
      || jsonb_build_object('bot', v_bot_prior.result);
  end if;

  if not atum_private.company_admitted(p_actor) then
    raise exception 'company_creation_closed' using errcode = '42501';
  end if;
  if (select count(*) from atum_private.company_workspaces where created_by = p_actor) >= 10 then
    raise exception 'matrix_company_limit' using errcode = 'PT429', detail = '86400';
  end if;
  if (select count(*) from atum_private.company_memberships where member = p_actor) >= 100 then
    raise exception 'matrix_company_limit' using errcode = 'PT429', detail = '86400';
  end if;

  -- Validate avatarMxc homeserver against actor's issuer homeserver when present.
  if v_bot_avatar is not null then
    declare
      v_actor_hs text;
      v_avatar_hs text := substring(v_bot_avatar from '^mxc://([^/]+)/[^/]+$');
    begin
      select substring(h.matrix_user from '^@[^:]+:(.+)$') into v_actor_hs
      from atum_private.human_matrix_users h
      where h.principal = p_actor and h.issuer = v_issuer
      limit 1;
      if v_actor_hs is not null and lower(v_avatar_hs) <> lower(v_actor_hs) then
        raise exception 'matrix_invalid';
      end if;
    end;
  end if;

  -- Ordering: workspace -> canonical profile row (seeded first by trigger) ->
  -- optional pending handle hold -> membership -> #general channel.
  perform set_config('atum.create_bot_display_name', coalesce(v_bot_name, ''), true);
  perform set_config('atum.create_bot_avatar_mxc', coalesce(v_bot_avatar, ''), true);

  insert into atum.principals(kind) values ('organization') returning id into v_company;
  insert into atum_private.company_workspaces(principal, issuer, display_name, created_by)
    values (v_company, v_issuer, v_name, p_actor);

  perform set_config('atum.create_bot_display_name', '', true);
  perform set_config('atum.create_bot_avatar_mxc', '', true);

  -- Optional pre-binding handle hold: an unavailable/reserved name never fails creation.
  if v_bot_handle is not null then
    if (select approved_at from atum_private.alias_policy_versions where version = v_version) is not null
      and atum_private.alias_refusal(v_bot_handle, 'agent', v_version, false) is null
    then
      a := atum_private.alias_lock(v_bot_handle);
      if atum_private.alias_open_to(a, v_company) then
        v_hold_req := atum_private.company_bot_release_request('create-bot-hold', v_request);
        update atum_private.aliases
          set state = 'held_unassigned', holder = v_company, held_until = null,
              policy_version = v_version, updated_at = now()
          where handle = v_bot_handle
          returning * into a;
        insert into atum_private.alias_events (
          handle, action, from_state, to_state, generation, holder,
          actor_principal, request, policy_version
        ) values (
          v_bot_handle, 'hold', 'available', 'held_unassigned', a.generation, v_company,
          p_actor, v_hold_req, v_version
        );
        update atum_private.company_bot_profiles
          set desired_handle = v_bot_handle, updated_at = clock_timestamp()
          where company = v_company;
        v_held_handle := v_bot_handle;
        v_handle_status := 'pending';
      else
        v_handle_status := 'unavailable';
      end if;
    else
      v_handle_status := 'unavailable';
    end if;
  end if;

  insert into atum_private.company_memberships(company, member, role, state, invited_by, accepted_at)
    values (v_company, p_actor, 'admin', 'active', p_actor, clock_timestamp());
  perform atum_private.company_member_ref(v_company, p_actor);
  insert into atum_private.company_channels(company, display_name, visibility, state, project, created_by, system_key)
    values (v_company, 'general', 'company', 'provisioning', null, p_actor, 'default');

  select * into bp from atum_private.company_bot_profiles where company = v_company;
  v_bot_result := jsonb_build_object(
    'displayName', atum_private.company_cos_name(v_company),
    'isNamed', bp.display_name is not null,
    'handle', v_held_handle,
    'handleStatus', v_handle_status,
    'avatarMxc', bp.avatar_mxc,
    'profileRevision', bp.profile_revision
  );

  insert into atum_private.company_requests(actor, request, operation, requested_company, input, result_company)
    values (p_actor, v_request, 'create', null, p_input, v_company);
  insert into atum_private.company_bot_profile_requests(actor, request, company, operation, input, result)
    values (p_actor, v_request, v_company, 'workspace_create', p_input, v_bot_result);

  return atum_private.company_snapshot_v11(p_actor, v_company) || jsonb_build_object('bot', v_bot_result);
end $$;

-- ── 9. Controller definition head/body read & revision-ordered reconcile RPCs ──────────
create function atum.company_bot_definition_read(
  p_controller uuid, p_credential_digest text, p_executor uuid, p_include_body boolean default false
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_company uuid;
  v_company_name text;
  v_enabled boolean;
  bp atum_private.company_bot_profiles;
  v_result jsonb;
begin
  if p_executor is null or not atum_private.cloud_controller_current(p_controller, p_credential_digest) then
    raise exception 'matrix_denied';
  end if;

  -- Re-authorize the executor's CURRENT live company binding (shared channel agent,
  -- private CoS pair agent, or active fleet default CoS).
  select a.company, w.display_name, a.enabled
    into v_company, v_company_name, v_enabled
  from atum_private.company_ai_agents a
  join atum_private.company_ai_identity_jobs j on j.company = a.company and j.executor = a.executor
  join atum_private.company_workspaces w on w.principal = a.company
  join atum.matrix_executors e on e.id = a.executor and e.owner = a.company and e.agent = a.agent
  where a.executor = p_executor
    and j.controller = p_controller
    and w.retired_at is null
    and a.enabled
    and a.state in ('preparing', 'ready')
    and e.state in ('creating', 'active');

  if v_company is null then
    select b.company, w.display_name, coalesce(ca.enabled, true)
      into v_company, v_company_name, v_enabled
    from atum_private.company_private_cos_bindings b
    join atum_private.company_private_cos_pairs pair on pair.membership_incarnation = b.membership_incarnation
    join atum_private.company_private_cos_identity_jobs j on j.membership_incarnation = b.membership_incarnation
    join atum_private.company_memberships cm on cm.company = b.company and cm.member = b.member
    join atum_private.company_workspaces w on w.principal = b.company
    join atum.matrix_executors e on e.id = b.executor and e.owner = b.company and e.agent = b.agent
    left join atum_private.company_ai_agents ca on ca.company = b.company
    where b.executor = p_executor
      and j.controller = p_controller
      and pair.state in ('preparing', 'ready')
      and cm.state = 'active'
      and w.retired_at is null
      and e.state in ('creating', 'active')
      and coalesce(ca.enabled, true);
  end if;

  if v_company is null then
    raise exception 'matrix_denied';
  end if;

  select * into bp from atum_private.company_bot_profiles where company = v_company;
  if not found then
    insert into atum_private.company_bot_profiles (company) values (v_company) on conflict (company) do nothing;
    select * into bp from atum_private.company_bot_profiles where company = v_company;
  end if;

  v_result := jsonb_build_object(
    'schemaVersion', 1,
    'companyId', v_company,
    'companyName', v_company_name,
    'displayName', atum_private.company_cos_name(v_company),
    'profileRevision', bp.profile_revision,
    'definitionRevision', bp.definition_revision,
    'enabled', v_enabled
  );
  if coalesce(p_include_body, false) then
    v_result := v_result || jsonb_build_object('definition', bp.definition);
  end if;
  return v_result;
end $$;

create function atum.company_bot_profile_reconcile_work(
  p_controller uuid, p_credential_digest text, p_cursor text default null
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  after_company uuid;
  items jsonb;
  next_cursor text;
begin
  if not atum_private.cloud_controller_current(p_controller, p_credential_digest)
    or (p_cursor is not null and p_cursor !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$')
  then
    raise exception 'matrix_denied';
  end if;
  after_company := p_cursor::uuid;

  with candidates as (
    select bp.company, bp.profile_revision, bp.reconciled_profile_revision,
      row_number() over (order by bp.company) as pos
    from atum_private.company_bot_profiles bp
    join atum_private.company_workspaces w on w.principal = bp.company and w.retired_at is null
    join atum_private.company_ai_agents a on a.company = bp.company
    join atum_private.company_ai_identity_jobs j on j.company = bp.company and j.controller = p_controller
    where (after_company is null or bp.company > after_company)
      and (
        bp.profile_revision > bp.reconciled_profile_revision
        or a.agent <> all(bp.reconciled_agents)
        or exists (
          select 1 from atum_private.company_private_cos_bindings b
          join atum_private.company_private_cos_pairs pair using (membership_incarnation)
          where b.company = bp.company and pair.state in ('preparing', 'ready')
            and b.agent <> all(bp.reconciled_agents)
        )
        or exists (
          select 1 from atum_private.aliases al
          where al.state = 'held_unassigned' and al.holder = bp.company and al.held_until is null
        )
      )
    order by bp.company
    limit 101
  )
  select
    coalesce(jsonb_agg(jsonb_build_object(
      'companyId', c.company,
      'profileRevision', c.profile_revision,
      'reconciledProfileRevision', c.reconciled_profile_revision
    ) order by c.company) filter (where c.pos <= 100), '[]'::jsonb),
    case when count(*) > 100 then (
      jsonb_agg(c.company::text order by c.company) filter (where c.pos = 100)
    )->>0 else null end
  into items, next_cursor
  from candidates c;

  return jsonb_build_object('schemaVersion', 1, 'items', items, 'nextCursor', next_cursor);
end $$;

create function atum.company_bot_profile_reconcile_plan(
  p_controller uuid, p_credential_digest text, p_company uuid
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  bp atum_private.company_bot_profiles;
  v_handle text;
  v_targets jsonb;
begin
  if p_company is null or not atum_private.cloud_controller_current(p_controller, p_credential_digest) then
    raise exception 'matrix_denied';
  end if;

  perform 1 from atum_private.company_workspaces where principal = p_company and retired_at is null for update;
  if not found then raise exception 'matrix_denied'; end if;

  -- Controller must own either the shared agent job or a live private CoS job for this company.
  if not exists (
    select 1 from atum_private.company_ai_identity_jobs j
    where j.company = p_company and j.controller = p_controller
  ) and not exists (
    select 1 from atum_private.company_private_cos_identity_jobs pj
    where pj.company = p_company and pj.controller = p_controller and pj.state <> 'retired'
  ) then
    raise exception 'matrix_denied';
  end if;

  insert into atum_private.company_bot_profiles (company) values (p_company) on conflict (company) do nothing;
  select * into bp from atum_private.company_bot_profiles where company = p_company for update;

  -- Atomically assign any pending company hold onto the bound shared agent.
  v_handle := atum_private.company_bot_assign_held_handle(p_company);

  select coalesce(jsonb_agg(t order by t->>'kind', t->>'agentPrincipal'), '[]'::jsonb)
    into v_targets
  from (
    select jsonb_build_object(
      'kind', 'shared',
      'agentPrincipal', a.agent,
      'issuer', m.issuer,
      'masUser', m.mas_user,
      'matrixUser', m.matrix_user
    ) as t
    from atum_private.company_ai_agents a
    join atum.matrix_agents m on m.owner = p_company and m.principal = a.agent
    where a.company = p_company
    union all
    select jsonb_build_object(
      'kind', 'private',
      'agentPrincipal', b.agent,
      'issuer', m.issuer,
      'masUser', m.mas_user,
      'matrixUser', m.matrix_user
    ) as t
    from atum_private.company_private_cos_bindings b
    join atum_private.company_private_cos_pairs pair on pair.membership_incarnation = b.membership_incarnation
    join atum.matrix_agents m on m.owner = p_company and m.principal = b.agent
    where b.company = p_company and pair.state in ('preparing', 'ready')
  ) rows;

  return jsonb_build_object(
    'schemaVersion', 1,
    'companyId', p_company,
    'profileRevision', bp.profile_revision,
    'reconciledProfileRevision', bp.reconciled_profile_revision,
    'needsReconcile', bp.profile_revision > bp.reconciled_profile_revision or exists (
      select 1 from jsonb_array_elements(v_targets) t
      where (t->>'agentPrincipal')::uuid <> all(bp.reconciled_agents)
    ),
    'displayName', atum_private.company_cos_name(p_company),
    'avatarMxc', bp.avatar_mxc,
    'handle', v_handle,
    'targets', v_targets
  );
end $$;

create function atum.company_bot_profile_reconcile_complete(
  p_controller uuid, p_credential_digest text, p_company uuid, p_applied_revision bigint,
  p_applied_agents uuid[]
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  bp atum_private.company_bot_profiles;
  v_applied boolean := false;
  v_handle text;
begin
  if p_company is null or p_applied_revision is null or p_applied_revision < 1
    or not atum_private.cloud_controller_current(p_controller, p_credential_digest)
  then
    raise exception 'matrix_denied';
  end if;

  perform 1 from atum_private.company_workspaces where principal = p_company and retired_at is null for update;
  if not found then raise exception 'matrix_denied'; end if;

  if not exists (
    select 1 from atum_private.company_ai_identity_jobs j
    where j.company = p_company and j.controller = p_controller
  ) and not exists (
    select 1 from atum_private.company_private_cos_identity_jobs pj
    where pj.company = p_company and pj.controller = p_controller and pj.state <> 'retired'
  ) then
    raise exception 'matrix_denied';
  end if;

  select * into bp from atum_private.company_bot_profiles where company = p_company for update;
  if not found then raise exception 'matrix_not_found'; end if;
  if p_applied_revision > bp.profile_revision or coalesce(cardinality(p_applied_agents), 0) = 0
    or array_position(p_applied_agents, null) is not null then
    raise exception 'matrix_invalid';
  end if;

  -- A binding can arrive between the plan and Matrix I/O. Acknowledge only
  -- agents actually updated, never the set of bindings observed at completion.
  if p_applied_revision = bp.profile_revision and (
    p_applied_revision > bp.reconciled_profile_revision or not bp.reconciled_agents @> p_applied_agents
  ) then
    update atum_private.company_bot_profiles
      set reconciled_profile_revision = p_applied_revision, reconciled_agents = p_applied_agents,
          updated_at = clock_timestamp()
      where company = p_company
      returning * into bp;
    v_applied := true;
  elsif p_applied_revision < bp.reconciled_profile_revision and bp.reconciled_agents && p_applied_agents then
    -- A delayed HTTP writer may have finished last. Never accept the older
    -- revision, but schedule a fresh projection of the current one.
    update atum_private.company_bot_profiles set reconciled_agents = '{}'
      where company = p_company;
  end if;

  select (atum.alias_of(a.agent)->>'handle') into v_handle
  from atum_private.company_ai_agents a where a.company = p_company;

  return jsonb_build_object(
    'schemaVersion', 1,
    'companyId', p_company,
    'profileRevision', bp.profile_revision,
    'reconciledProfileRevision', bp.reconciled_profile_revision,
    'applied', v_applied,
    'handle', v_handle
  );
end $$;

-- ── 10. Strict ACL pinning (private helpers revoked, public RPCs service_role only) ────
do $acl$
declare f record;
begin
  for f in
    select p.oid::regprocedure fn, n.nspname
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where (n.nspname = 'atum_private' and p.proname in (
      'company_bot_release_request', 'company_bot_name_accept', 'company_bot_default_name',
      'company_cos_name', 'company_bot_homeserver', 'company_bot_avatar_accept',
      'company_bot_release_pending_holds', 'company_bot_assign_held_handle',
      'company_bot_profile_on_create', 'company_bot_profile_on_retire',
      'company_onboarding_channel_insert', 'company_ai_view', 'company_bot_projection'
    )) or (n.nspname = 'atum' and p.proname in (
      'company_ai_profile_read', 'company_ai_profile_write',
      'company_private_cos_profile_read', 'company_private_cos_identity_plan',
      'company_bot_ensure_default_cos', 'company_bot_create', 'company_bot_update', 'company_bot_retire',
      'company_bot_profile_read', 'company_bot_profile_write',
      'company_bot_handle_check', 'company_bot_handle', 'alias_operator_hold_company',
      'company_workspace_create_v12', 'company_bot_definition_read',
      'company_bot_profile_reconcile_work', 'company_bot_profile_reconcile_plan',
      'company_bot_profile_reconcile_complete'
    ))
  loop
    execute format('revoke all on function %s from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress', f.fn);
    if f.nspname = 'atum' then
      execute format('grant execute on function %s to service_role', f.fn);
    end if;
  end loop;
end $acl$;

commit;
