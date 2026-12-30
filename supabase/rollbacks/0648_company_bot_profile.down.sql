-- Rollback for 0648_company_bot_profile.sql.
-- Restores 0432 and 0613 function bodies verbatim and drops 0648 objects idempotently.
begin;
set local lock_timeout = '10s';

drop trigger if exists a_company_bot_profile_on_create on atum_private.company_workspaces;
drop trigger if exists company_bot_profile_on_retire on atum_private.company_workspaces;

drop function if exists atum.company_bot_profile_reconcile_complete(uuid, text, uuid, bigint, uuid[]);
drop function if exists atum.company_bot_profile_reconcile_plan(uuid, text, uuid);
drop function if exists atum.company_bot_profile_reconcile_work(uuid, text, text);
drop function if exists atum.company_bot_definition_read(uuid, text, uuid, boolean);
drop function if exists atum.company_workspace_create_v12(uuid, jsonb);
drop function if exists atum.company_bot_handle(uuid, uuid, text, uuid);
drop function if exists atum.company_bot_handle_check(uuid, uuid, text);
drop function if exists atum.alias_operator_hold_company(text, text, uuid, text, uuid);
drop function if exists atum.company_bot_profile_write(uuid, uuid, jsonb);
drop function if exists atum.company_bot_profile_read(uuid, uuid);

drop function if exists atum_private.company_bot_profile_on_retire();
drop function if exists atum_private.company_bot_profile_on_create();
drop function if exists atum_private.company_bot_assign_held_handle(uuid);
drop function if exists atum_private.company_bot_release_pending_holds(uuid, text, uuid, text, uuid, text);
drop function if exists atum_private.company_bot_avatar_accept(uuid, text);
drop function if exists atum_private.company_bot_homeserver(uuid);
drop function if exists atum_private.company_bot_default_name(text, text);
drop function if exists atum_private.company_bot_name_accept(text);
drop function if exists atum_private.company_bot_release_request(text, uuid);

drop table if exists atum_private.company_bot_profile_requests;
drop table if exists atum_private.company_bot_profiles;

-- Restore 0432 functions verbatim.
create or replace function atum_private.company_cos_agent_seed() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if new.display_name is null then new.display_name:=atum_private.company_cos_name(new.company);end if;
 return new;
end $$;

create or replace function atum_private.company_cos_name(p_company uuid) returns text
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
 select coalesce((select display_name from atum_private.company_ai_agents where company=p_company),
 (select display_name||' CoS' from atum_private.company_workspaces where principal=p_company))
$$;

create or replace function atum_private.company_ai_view(p_actor uuid,p_company uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum_private.company_ai_agents; m atum.matrix_agents; can_manage boolean;
begin
  perform atum_private.company_role_v13(p_actor,p_company);
  select * into a from atum_private.company_ai_agents where company=p_company;
  select * into m from atum.matrix_agents where owner=p_company and principal=a.agent;
  if a.company is null or m.principal is null then
    raise exception 'matrix_unavailable' using errcode='PT503';
  end if;
  select owner=p_actor into can_manage from atum_private.company_workspaces where principal=p_company;
  return jsonb_build_object('schemaVersion',1,'companyId',p_company,
    'agent',jsonb_build_object('principal',a.agent,'userId',m.matrix_user,'displayName',a.display_name),
    'displayName',a.display_name,'role','chief_of_staff','handle',(atum.alias_of(a.agent)->>'handle'),
    'profileRevision',a.profile_revision,'avatarMxc',a.avatar_mxc,'notes',a.notes,
    'enabled',a.enabled,'revision',a.revision,'state',atum_private.company_ai_current_state(a),
    'canManage',coalesce(can_manage,false));
end $$;

create or replace function atum.company_ai_profile_read(p_actor uuid,p_company uuid) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
 select atum_private.company_ai_view(p_actor,p_company)||jsonb_build_object(
  'canEditProfile',atum_private.company_role_v13(p_actor,p_company) in ('owner','admin'))
$$;

create or replace function atum.company_private_cos_profile_read(p_actor uuid,p_company uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare p atum_private.company_private_cos_pairs;a atum_private.company_ai_agents;
 agent_id uuid;
begin
 perform atum_private.company_role_v13(p_actor,p_company);
 select * into p from atum_private.company_private_cos_pairs where company=p_company and member=p_actor
  and state in ('uncreated','preparing','ready');
 if not found then raise exception 'matrix_denied';end if;
 select * into a from atum_private.company_ai_agents where company=p_company;
 select agent into agent_id from atum_private.company_private_cos_identity_jobs where membership_incarnation=p.membership_incarnation;
 return jsonb_build_object('schemaVersion',1,'pair',atum_private.company_private_cos_pair_json(p),
  'displayName',coalesce(p.name_override,atum_private.company_cos_name(p_company)),
  'role','chief_of_staff','handle',(atum.alias_of(agent_id)->>'handle'),
  'profileRevision',p.profile_revision,'nameInherited',p.name_override is null,
  'avatarMxc',a.avatar_mxc,'notes',coalesce(a.notes,''),'memberNotes',p.member_notes);
end $$;

create or replace function atum.company_ai_profile_write(p_actor uuid,p_company uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare prior atum_private.company_cos_profile_requests;v_result jsonb;v_request uuid;
 v_revision bigint;v_incarnation uuid;v_name text;
begin
 if p_input is null or jsonb_typeof(p_input)<>'object' or not p_input ?& array['schemaVersion', 'requestId', 'expectedRevision']
  or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('schemaVersion','requestId','expectedRevision','displayName','notes','avatarMxc'))
  or p_input->'schemaVersion'<>'1'::jsonb or not atum_private.json_uuid(p_input->'requestId')
  or atum_private.json_int(p_input->'expectedRevision',1,9007199254740990) is null
  or not p_input ?| array['displayName', 'notes', 'avatarMxc'] then raise exception 'matrix_invalid';end if;
 perform 1 from atum_private.company_workspaces where principal=p_company and retired_at is null for share;
 if not found then raise exception 'matrix_denied';end if;
 perform 1 from atum_private.company_memberships where company=p_company and member=p_actor and state='active' for share;
 if atum_private.company_role_v13(p_actor,p_company) not in ('owner','admin') then raise exception 'matrix_denied';end if;
 v_request:=(p_input->>'requestId')::uuid;
 perform pg_advisory_xact_lock(hashtextextended('cos-profile:'||p_actor::text||':'||v_request::text,432));
 select * into prior from atum_private.company_cos_profile_requests where actor=p_actor and request=v_request;
 if found then
  if prior.company<>p_company or prior.kind<>'company' or prior.input<>p_input then
   raise exception 'matrix_request_conflict' using errcode='PT409';end if;
  return prior.result;
 end if;
 select profile_revision into v_revision from atum_private.company_ai_agents where company=p_company for update;
 if not found then raise exception 'matrix_unavailable' using errcode='PT503';end if;
 if v_revision<>(p_input->>'expectedRevision')::bigint then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
 if p_input ? 'displayName' then
  if jsonb_typeof(p_input->'displayName')<>'string' then raise exception 'matrix_invalid';end if;
  v_name:=atum_private.company_cos_name_accept(p_input->>'displayName');
 end if;
 if p_input ? 'notes' and (jsonb_typeof(p_input->'notes')<>'string' or char_length(p_input->>'notes')>16000) then raise exception 'matrix_invalid';end if;
 if p_input ? 'avatarMxc' and p_input->'avatarMxc'<>'null'::jsonb and
  (jsonb_typeof(p_input->'avatarMxc')<>'string' or char_length(p_input->>'avatarMxc')>1024
   or (p_input->>'avatarMxc') !~ '^mxc://[^/[:space:]]+/[^/[:space:]]+$') then raise exception 'matrix_invalid';end if;
 update atum_private.company_ai_agents set display_name=case when p_input ? 'displayName' then v_name else display_name end,
 notes=case when p_input ? 'notes' then p_input->>'notes' else notes end,
 avatar_mxc=case when p_input ? 'avatarMxc' then p_input->>'avatarMxc' else avatar_mxc end,
 profile_revision=profile_revision+1 where company=p_company;
 v_result:=atum.company_ai_profile_read(p_actor,p_company);
 insert into atum_private.company_cos_profile_requests values(p_actor,v_request,p_company,'company',v_incarnation,p_input,v_result);
 return v_result;
end $$;

create or replace function atum_private.company_onboarding_channel_insert() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare w atum_private.company_workspaces;b atum_private.company_boards;j atum_private.company_ai_identity_jobs;
  v_card uuid;v_body text;v_name text;
begin
  if new.system_key is distinct from 'default' then return new;end if;
  perform atum_private.company_onboarding_random_channel(new.company);
  select * into w from atum_private.company_workspaces where principal=new.company;
  if w.onboarding_seed_version<>2 then return new;end if;
  select * into b from atum_private.company_boards where company=new.company;
  select * into j from atum_private.company_ai_identity_jobs where company=new.company;
  v_card:=md5('atum.company-board.welcome/2:card:'||new.company::text||':getting_started')::uuid;
  if b.company is null or j.company is null or not exists(select 1 from atum_private.company_board_cards
      where company=new.company and id=v_card) then raise exception '0368 onboarding seed incomplete';end if;
  -- At most 120 name characters + 112 fixed characters, below the 240-char check.
  -- PostgreSQL left(text,n) truncates characters safely, never a UTF-8 byte sequence.
  v_name:=left(atum_private.company_cos_name(new.company),120);
  v_body:=case when w.onboarding_locale='vi'
    then 'Chào bạn, mình là '||v_name||', Chief of Staff của bạn. Hãy kể công ty làm gì để mình giúp công việc tiến triển.'
    else 'Hi, I’m '||v_name||', your Chief of Staff. Tell me what the company does and I’ll keep things moving.' end;
  insert into atum_private.company_onboarding_welcomes(
    id,company,channel,board,card,agent,executor,locale,body,transaction_id)
  values(md5('atum.company-welcome/1:'||new.company::text)::uuid,new.company,new.id,b.id,v_card,
    j.agent,j.executor,w.onboarding_locale,v_body,
    'atum-company-welcome-'||md5('atum.company-welcome/1:txn:'||new.company::text))
  on conflict(company) do nothing;
  return new;
end $$;

create or replace function atum.company_private_cos_identity_plan(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare j atum_private.company_private_cos_identity_jobs;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,array['schemaVersion','membershipIncarnation'])
    or p_input->>'schemaVersion'<>'1' or not atum_private.json_uuid(p_input->'membershipIncarnation')
    or not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_invalid';end if;
  select * into j from atum_private.company_private_cos_identity_jobs where executor=p_executor
    and controller=p_controller and membership_incarnation=(p_input->>'membershipIncarnation')::uuid for update;
  if not found or j.state='retired' then raise exception 'matrix_denied';end if;
  return jsonb_build_object('schemaVersion',1,'membershipIncarnation',j.membership_incarnation,
    'executorId',j.executor,'agentPrincipal',j.agent,'homeId',j.home,'username',j.username,'displayName',coalesce((select name_override from atum_private.company_private_cos_pairs where membership_incarnation=j.membership_incarnation),atum_private.company_cos_name(j.company)),
    'state',case when j.state='desired' then 'provision' when j.state='attention' then 'recover' else 'existing' end,
    '_issuer',j.issuer,'_masUser',j.mas_user,'_matrixUser',j.matrix_user);
end $$;

-- Restore 0613 functions verbatim.
create or replace function atum_private.company_bot_projection(b atum_private.company_bots) returns jsonb
language sql stable set search_path = pg_catalog, pg_temp as $$
  select to_jsonb(b) - 'created_by' || jsonb_build_object('avatar_url',
    case b.avatar_mode when 'company_logo' then w.avatar_uri else b.avatar_url end,
    'channels', coalesce((select jsonb_agg(jsonb_build_object('channel',a.channel,'active',a.active,'revision',a.revision) order by a.channel)
      from atum_private.company_bot_channel_admissions a where a.company = b.company and a.bot = b.id), '[]'::jsonb))
  from atum_private.company_workspaces w where w.principal = b.company
$$;

create or replace function atum.company_bot_ensure_default_cos(p_actor uuid, p_company uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  perform atum_private.company_fleet_admin(p_actor,p_company);
  return atum_private.company_bot_projection(atum_private.company_default_cos(p_company,p_actor));
end $$;

create or replace function atum.company_bot_create(p_actor uuid, p_company uuid, p_input jsonb) returns jsonb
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

create or replace function atum.company_bot_update(p_actor uuid, p_company uuid, p_bot uuid, p_expected_revision bigint, p_input jsonb)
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

create or replace function atum.company_bot_retire(p_actor uuid, p_company uuid, p_bot uuid, p_expected_revision bigint)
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

commit;
