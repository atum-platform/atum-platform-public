-- Owner-private advisory meetings. This is additive to ordinary groups: a
-- conversation's context mode is immutable and an old room can never acquire
-- this audience merely because its roster later changes.
create type atum.conversation_context_mode as enum ('ordinary', 'private_advisory');
alter table atum.conversations add column context_mode atum.conversation_context_mode not null default 'ordinary',
  add column audience_revision bigint not null default 1 check (audience_revision >= 1),
  add column advisory_context_revision bigint not null default 1 check (advisory_context_revision >= 1);
alter table atum.apps add column advisory_context_profile text;
alter table atum.apps add constraint apps_advisory_context_profile_check
  check (advisory_context_profile is null or advisory_context_profile='atum.turn-advisory/1');
update atum.apps set advisory_context_profile='atum.turn-advisory/1' where slug='moon';

-- The original owner FK cascades conversation deletion. Retire an advisory
-- transcript before its owner is deleted and detach only that retired record.
alter table atum.conversations alter column user_id drop not null;
create function atum_private.retire_private_advisory_owner_delete()
returns trigger language plpgsql security definer set search_path='' as $$
declare room_id uuid;
begin
  for room_id in select id from atum.conversations where user_id=old.id and context_mode='private_advisory' and retired_at is null for update loop
    update atum.private_advisory_turn_jobs set status='cancelled',lease_token=null,lease_expires_at=null,last_error_code='owner_deleted' where conversation_id=room_id and status in ('queued','running');
    update atum.private_advisory_rounds set status='stopped',completed_at=clock_timestamp() where conversation_id=room_id and status='running';
    delete from atum.private_advisory_advisors where conversation_id=room_id;
    update atum.conversations set retired_at=clock_timestamp(),user_id=null where id=room_id;
  end loop;
  return old;
end; $$;
create trigger private_advisory_owner_delete before delete on auth.users for each row execute function atum_private.retire_private_advisory_owner_delete();

create table atum_private.private_advisory_context_invalidations (
  conversation_id uuid not null references atum.conversations(id) on delete cascade,
  message_id uuid not null,
  version integer not null check (version >= 1),
  kind text not null check (kind in ('recalled','superseded')),
  context_revision bigint not null check (context_revision >= 1),
  primary key (conversation_id,message_id,version,kind)
);
alter table atum_private.private_advisory_context_invalidations enable row level security;
revoke all on atum_private.private_advisory_context_invalidations from public, anon, authenticated, service_role;

create table atum_private.private_advisory_runtime_settings (
  singleton boolean primary key default true check (singleton),
  enabled boolean not null default false
);
insert into atum_private.private_advisory_runtime_settings(singleton) values (true);
alter table atum_private.private_advisory_runtime_settings enable row level security;
revoke all on atum_private.private_advisory_runtime_settings from public, anon, authenticated, service_role;

create table atum.private_advisory_advisors (
  id uuid primary key default gen_random_uuid(),
  conversation_id uuid not null references atum.conversations(id) on delete cascade,
  target_type text not null check (target_type in ('specialist','assistant')),
  specialist_id text,
  assistant_id uuid references atum.assistants(id),
  audience_revision bigint not null check (audience_revision >= 1),
  added_at timestamptz not null default clock_timestamp(),
  removed_at timestamptz,
  check ((target_type='specialist' and specialist_id ~ '^[a-z][a-z0-9-]{0,62}$' and assistant_id is null)
    or (target_type='assistant' and assistant_id is not null and specialist_id is null))
);
create unique index private_advisory_active_target on atum.private_advisory_advisors
  (conversation_id, target_type, specialist_id, assistant_id) nulls not distinct where removed_at is null;
alter table atum.private_advisory_advisors enable row level security;
revoke all on atum.private_advisory_advisors from public, anon, authenticated;
grant all on atum.private_advisory_advisors to service_role;

create table atum.private_advisory_rounds (
  id uuid primary key default gen_random_uuid(),
  conversation_id uuid not null references atum.conversations(id) on delete cascade,
  owner_user_id uuid not null references auth.users(id) on delete cascade,
  source_message_id uuid not null references atum.messages(id) on delete cascade,
  audience_revision bigint not null check (audience_revision >= 1),
  pass integer not null check (pass >= 1),
  status text not null default 'running' check (status in ('running','completed','stopped','failed')),
  created_at timestamptz not null default clock_timestamp(),
  completed_at timestamptz,
  unique (conversation_id, pass)
);
create table atum.private_advisory_turn_jobs (
  id uuid primary key default gen_random_uuid(),
  round_id uuid not null references atum.private_advisory_rounds(id) on delete cascade,
  conversation_id uuid not null references atum.conversations(id) on delete cascade,
  owner_user_id uuid not null references auth.users(id) on delete cascade,
  source_message_id uuid not null references atum.messages(id) on delete cascade,
  audience_revision bigint not null check (audience_revision >= 1),
  slot integer not null check (slot >= 1),
  target_type text not null check (target_type in ('specialist','assistant')),
  specialist_id text,
  assistant_id uuid references atum.assistants(id),
  app_id uuid references atum.apps(id),
  status text not null default 'queued' check (status in ('queued','running','completed','cancelled','failed')),
  attempts integer not null default 0 check (attempts between 0 and 3),
  lease_token uuid, lease_expires_at timestamptz, terminal_reply_id uuid references atum.messages(id),
  request_snapshot jsonb, request_digest text check (request_digest is null or request_digest ~ '^[0-9a-f]{64}$'),
  last_error_code text, created_at timestamptz not null default clock_timestamp(), updated_at timestamptz not null default clock_timestamp(),
  check ((target_type='specialist' and specialist_id is not null and assistant_id is null and app_id is not null)
    or (target_type='assistant' and assistant_id is not null and specialist_id is null)),
  check ((status='running') = (lease_token is not null and lease_expires_at is not null)),
  unique (round_id, slot)
);
create index private_advisory_jobs_claim on atum.private_advisory_turn_jobs(round_id, slot) where status='queued';
create unique index private_advisory_round_target on atum.private_advisory_turn_jobs
  (round_id,target_type,coalesce(specialist_id,''),coalesce(assistant_id,'00000000-0000-0000-0000-000000000000'::uuid));
alter table atum.private_advisory_rounds enable row level security;
alter table atum.private_advisory_turn_jobs enable row level security;
revoke all on atum.private_advisory_rounds, atum.private_advisory_turn_jobs from public, anon, authenticated;
grant all on atum.private_advisory_rounds, atum.private_advisory_turn_jobs to service_role;

create function atum.is_private_advisory_conversation(target_conversation_id uuid)
returns boolean language sql stable security definer set search_path='' as $$
  select exists(select 1 from atum.conversations where id=target_conversation_id and kind='group' and context_mode='private_advisory');
$$;

-- Provider and owner runners receive attributed meeting projections, never
-- unbounded canonical message text.  Stored messages remain byte-for-byte
-- unchanged; this only bounds one `AdvisoryMessageSchema` projection.
create function atum_private.private_advisory_context_text(target_text text)
returns text language sql immutable strict set search_path='' as $$
  select case when char_length(target_text) <= 20000 then target_text
    else left(target_text,19988) || E'\n[truncated]'
  end;
$$;

create function atum_private.bump_private_advisory_context()
returns trigger language plpgsql security definer set search_path='' as $$
declare next_revision bigint; room_id uuid; invalidation_kind text;
begin
  if tg_op='INSERT' then room_id:=new.conversation_id; else room_id:=old.conversation_id; end if;
  if not atum.is_private_advisory_conversation(room_id) then
    if tg_op='DELETE' then return old; end if;
    return new;
  end if;
  -- Every private advisory mutation takes the room lock before its
  -- conversation row or any job row.  Stop/remove take the same lock first,
  -- preventing an edit/publish/stop row-lock cycle.
  perform atum.lock_group_conversation(room_id);
  update atum.conversations set advisory_context_revision=advisory_context_revision+1 where id=room_id returning advisory_context_revision into next_revision;
  if tg_op='UPDATE' and (new.recalled_at is distinct from old.recalled_at or new.content is distinct from old.content or new.version is distinct from old.version) then
    -- A provider request freezes bytes only after preflight.  An edit/recall
    -- makes every in-flight snapshot for this meeting stale, so it must not
    -- publish after the source fence advances.
    update atum.private_advisory_turn_jobs
      set status='cancelled', lease_token=null, lease_expires_at=null,
          last_error_code='context_changed', updated_at=clock_timestamp()
      where conversation_id=room_id and status='running';
    invalidation_kind:=case when new.recalled_at is not null then 'recalled' else 'superseded' end;
    insert into atum_private.private_advisory_context_invalidations(conversation_id,message_id,version,kind,context_revision)
      values(room_id,new.id,old.version,invalidation_kind,next_revision) on conflict do nothing;
  end if;
  if tg_op='DELETE' then return old; end if;
  return new;
end; $$;
create trigger private_advisory_context_insert after insert on atum.messages for each row execute function atum_private.bump_private_advisory_context();
create trigger private_advisory_context_invalidate after update of content,version,recalled_at on atum.messages for each row execute function atum_private.bump_private_advisory_context();

create function atum_private.private_advisory_assert_owner(actor_user_id uuid, target_conversation_id uuid)
returns void language plpgsql security definer set search_path='' as $$
begin
  perform atum.lock_group_conversation(target_conversation_id);
  if not exists(select 1 from atum.conversations c join atum.conversation_participants p on p.conversation_id=c.id
    where c.id=target_conversation_id and c.context_mode='private_advisory' and c.retired_at is null
      and c.user_id=actor_user_id and p.user_id=actor_user_id and p.role='owner' and p.left_at is null) then
    raise exception 'forbidden' using errcode='42501';
  end if;
end; $$;

create function atum.private_advisory_specialist_availability(actor_user_id uuid,target_specialist text)
returns text language plpgsql stable security definer set search_path='' as $$
declare app atum.apps%rowtype; link_state jsonb;
begin
  select * into app from atum.apps where slug=lower(btrim(target_specialist));
  if not found then return 'not_registered'; end if;
  if app.status<>'active' or app.advisory_context_profile is distinct from 'atum.turn-advisory/1' then return 'unsupported'; end if;
  link_state:=atum_private.app_link_state(actor_user_id,app.id);
  if link_state->>'state'='linked' then return 'available'; end if;
  if link_state->>'state' in ('never_linked','unlinked') then return 'not_linked'; end if;
  return 'unavailable';
end; $$;

-- A private room has exactly its durable owner as human participant. The
-- constraint is deferred so atomic creation can insert the owner and roster.
create function atum_private.assert_private_advisory_roster(room_id uuid)
returns void language plpgsql security definer set search_path='' as $$
begin
  if exists(select 1 from atum.conversations c where c.id=room_id and c.context_mode='private_advisory' and c.retired_at is null) then
    if (select count(*) from atum.conversation_participants p where p.conversation_id=room_id and p.participant_type='user' and p.left_at is null)<>1
      or not exists(select 1 from atum.conversations c join atum.conversation_participants p on p.conversation_id=c.id
        where c.id=room_id and p.user_id=c.user_id and p.role='owner' and p.left_at is null)
      or not exists(select 1 from atum.private_advisory_advisors a where a.conversation_id=room_id and a.removed_at is null) then
      raise exception 'private_advisory_roster_invalid' using errcode='23514';
    end if;
  end if;
end; $$;
create function atum_private.enforce_private_advisory_conversation_roster()
returns trigger language plpgsql security definer set search_path='' as $$
begin
  perform atum_private.assert_private_advisory_roster(new.id);
  return null;
end; $$;
create function atum_private.enforce_private_advisory_member_roster()
returns trigger language plpgsql security definer set search_path='' as $$
begin
  if tg_op='DELETE' then perform atum_private.assert_private_advisory_roster(old.conversation_id);
  else perform atum_private.assert_private_advisory_roster(new.conversation_id); end if;
  return null;
end; $$;
create constraint trigger private_advisory_conversation_roster after insert or update on atum.conversations
  deferrable initially deferred for each row execute function atum_private.enforce_private_advisory_conversation_roster();
create constraint trigger private_advisory_participant_roster after insert or update or delete on atum.conversation_participants
  deferrable initially deferred for each row execute function atum_private.enforce_private_advisory_member_roster();
create constraint trigger private_advisory_advisor_roster after insert or update or delete on atum.private_advisory_advisors
  deferrable initially deferred for each row execute function atum_private.enforce_private_advisory_member_roster();

create function atum_private.private_advisory_human_guard()
returns trigger language plpgsql security definer set search_path='' as $$
begin
  if tg_op='DELETE' then
    return old;
  end if;
  if tg_op='INSERT' then
    -- Creation inserts the one owner; a second human (or a non-owner) is never
    -- admitted. The deferred roster check validates the complete transaction.
    if atum.is_private_advisory_conversation(new.conversation_id) and (new.participant_type<>'user' or new.role<>'owner'
      or not exists(select 1 from atum.conversations c where c.id=new.conversation_id and c.user_id=new.user_id)
      or exists(select 1 from atum.conversation_participants p where p.conversation_id=new.conversation_id and p.participant_type='user' and p.left_at is null)) then
      raise exception 'private_advisory_human_roster_immutable' using errcode='42501';
    end if;
  elsif tg_op='UPDATE' then
    if atum.is_private_advisory_conversation(new.conversation_id)
      and (new.user_id is distinct from old.user_id or new.role is distinct from old.role or new.left_at is distinct from old.left_at) then
      raise exception 'private_advisory_human_roster_immutable' using errcode='42501';
    end if;
  end if;
  return new;
end; $$;
create trigger private_advisory_human_guard before insert or update of user_id,role,left_at on atum.conversation_participants
  for each row execute function atum_private.private_advisory_human_guard();

create function atum.create_private_advisory_conversation(actor_user_id uuid, requested_title text, requested_advisors jsonb, client_operation_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare room_id uuid; item jsonb; target_type text; target_id text; app atum.apps%rowtype; event_id uuid; replay jsonb;
begin
  if requested_title is null or char_length(btrim(requested_title)) not between 1 and 80
    or jsonb_typeof(requested_advisors) is distinct from 'array' or jsonb_array_length(requested_advisors) not between 1 and 8 then
    raise exception 'invalid_request' using errcode='22023';
  end if;
  perform atum.group_assert_actor(actor_user_id);
  replay:=atum.group_operation_replay(actor_user_id,client_operation_id,'create_private_advisory',jsonb_build_object('title',btrim(requested_title),'advisors',requested_advisors));
  if replay is not null then return replay; end if;
  if not coalesce((select enabled from atum_private.private_advisory_runtime_settings where singleton),false) then
    raise exception 'private_advisory_disabled' using errcode='55000';
  end if;
  insert into atum.conversations(user_id,kind,title,context_mode) values(actor_user_id,'group',btrim(requested_title),'private_advisory') returning id into room_id;
  insert into atum.conversation_participants(conversation_id,participant_type,user_id,display_name,role)
    select room_id,'user',actor_user_id,h.display_name,'owner' from atum.handles h where h.user_id=actor_user_id;
  for item in select value from jsonb_array_elements(requested_advisors) loop
    if jsonb_typeof(item)<>'object' or (select count(*) from jsonb_object_keys(item))<>1
      or jsonb_typeof(item->'target')<>'object' or (select count(*) from jsonb_object_keys(item->'target'))<>2 then raise exception 'invalid_request' using errcode='22023'; end if;
    target_type:=item->'target'->>'type'; target_id:=item->'target'->>'id';
    if target_type='specialist' then
      select * into app from atum.apps where slug=target_id and status='active' and advisory_context_profile='atum.turn-advisory/1';
      if not found or atum.private_advisory_specialist_availability(actor_user_id,target_id)<>'available' then raise exception 'advisor_unavailable' using errcode='55000'; end if;
      insert into atum.private_advisory_advisors(conversation_id,target_type,specialist_id,audience_revision) values(room_id,'specialist',target_id,1);
    elsif target_type='assistant' and target_id ~* '^[0-9a-f-]{36}$' and exists(select 1 from atum.assistants where id=target_id::uuid and owner_user_id=actor_user_id and status='active') then
      insert into atum.private_advisory_advisors(conversation_id,target_type,assistant_id,audience_revision) values(room_id,'assistant',target_id::uuid,1);
    else raise exception 'advisor_unavailable' using errcode='55000'; end if;
  end loop;
  if (select count(*) from atum.private_advisory_advisors where conversation_id=room_id and removed_at is null)<>jsonb_array_length(requested_advisors) then raise exception 'invalid_request' using errcode='22023'; end if;
  event_id:=atum.group_record_event(room_id,actor_user_id,actor_user_id,'created');
  return atum.group_operation_commit(actor_user_id,client_operation_id,'create_private_advisory',jsonb_build_object('title',btrim(requested_title),'advisors',requested_advisors),jsonb_build_object('conversation_id',room_id,'event_id',event_id,'audience_revision',1,'replayed',false));
end; $$;

create function atum.private_advisory_mutate_advisor(actor_user_id uuid,target_conversation_id uuid,action text,target jsonb,expected_audience_revision bigint,client_operation_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare target_kind text; target_id text; revision bigint; app atum.apps%rowtype; replay jsonb;
begin
  if action not in ('add','remove') or jsonb_typeof(target)<>'object' or (select count(*) from jsonb_object_keys(target))<>2 then raise exception 'invalid_request' using errcode='22023'; end if;
  target_kind:=target->>'type'; target_id:=target->>'id';
  perform atum_private.private_advisory_assert_owner(actor_user_id,target_conversation_id);
  select audience_revision into revision from atum.conversations where id=target_conversation_id for update;
  if revision is distinct from expected_audience_revision then raise exception 'audience_revision_conflict' using errcode='40001'; end if;
  replay:=atum.group_operation_replay(actor_user_id,client_operation_id,'private_advisory_'||action,jsonb_build_object('conversation_id',target_conversation_id,'target',target,'revision',revision));
  if replay is not null then return replay; end if;
  if action='add' then
    if target_kind='specialist' then select * into app from atum.apps where slug=target_id and status='active' and advisory_context_profile='atum.turn-advisory/1';
      if not found or atum.private_advisory_specialist_availability(actor_user_id,target_id)<>'available' then raise exception 'advisor_unavailable' using errcode='55000'; end if;
      insert into atum.private_advisory_advisors(conversation_id,target_type,specialist_id,audience_revision) values(target_conversation_id,'specialist',target_id,revision+1);
    elsif target_kind='assistant' and target_id ~* '^[0-9a-f-]{36}$' and exists(select 1 from atum.assistants where id=target_id::uuid and owner_user_id=actor_user_id and status='active') then
      insert into atum.private_advisory_advisors(conversation_id,target_type,assistant_id,audience_revision) values(target_conversation_id,'assistant',target_id::uuid,revision+1);
    else raise exception 'advisor_unavailable' using errcode='55000'; end if;
  else
    update atum.private_advisory_advisors a set removed_at=clock_timestamp() where a.conversation_id=target_conversation_id and a.target_type=target_kind
      and coalesce(a.specialist_id,a.assistant_id::text)=target_id and a.removed_at is null;
    if not found then raise exception 'not_found' using errcode='P0001'; end if;
  end if;
  update atum.conversations set audience_revision=revision+1 where id=target_conversation_id;
  update atum.private_advisory_turn_jobs set status='cancelled',lease_token=null,lease_expires_at=null,last_error_code='audience_changed' where conversation_id=target_conversation_id and audience_revision=revision and status in ('queued','running');
  return atum.group_operation_commit(actor_user_id,client_operation_id,'private_advisory_'||action,jsonb_build_object('conversation_id',target_conversation_id,'target',target,'revision',revision),jsonb_build_object('conversation_id',target_conversation_id,'audience_revision',revision+1,'replayed',false));
end; $$;

-- Private-advisory creation uses the same group table/lock but its own dormant
-- rollout switch. Ordinary group creation semantics remain unchanged.
create or replace function atum.enforce_conversation_kind()
returns trigger language plpgsql security definer set search_path='' as $$
begin
  if tg_op='INSERT' then
    if new.kind is null then new.kind:=case when new.specialist is null then 'direct'::atum.conversation_kind else 'specialist'::atum.conversation_kind end; end if;
    if new.kind='group' and new.context_mode='ordinary' and not coalesce((select creation_enabled from atum_private.group_runtime_settings where singleton),false) then
      raise exception 'group_creation_disabled' using errcode='55000';
    end if;
    if new.kind='group' and new.context_mode='private_advisory' and not coalesce((select enabled from atum_private.private_advisory_runtime_settings where singleton),false) then
      raise exception 'private_advisory_disabled' using errcode='55000';
    end if;
  elsif old.kind is not null and new.kind is distinct from old.kind then
    raise exception 'conversation_kind_immutable' using errcode='42501';
  elsif new.context_mode is distinct from old.context_mode then
    raise exception 'conversation_mode_immutable' using errcode='42501';
  end if;
  -- Preserve the established group-owner deletion path: FK retirement sets the
  -- legacy creator reference to NULL, while reassignment remains immutable.
  if new.kind='group' and tg_op='UPDATE' and new.user_id is distinct from old.user_id and new.user_id is not null then
    raise exception 'conversation_creator_immutable' using errcode='42501';
  end if;
  return new;
end; $$;

create function atum.private_advisory_enqueue_round(actor_user_id uuid,target_conversation_id uuid,target_message_id uuid,explicit_target jsonb default null,is_continue boolean default false)
returns jsonb language plpgsql security definer set search_path='' as $$
declare source atum.messages%rowtype; room atum.conversations%rowtype; previous atum.private_advisory_rounds%rowtype;
  current_pass integer; round_id uuid; advisor atum.private_advisory_advisors%rowtype; slot_number integer:=0; app atum.apps%rowtype;
begin
  perform atum_private.private_advisory_assert_owner(actor_user_id,target_conversation_id);
  select * into source from atum.messages where id=target_message_id and conversation_id=target_conversation_id for update;
  if not found or source.sender_type<>'user' or source.sender_id<>actor_user_id::text or source.recalled_at is not null then raise exception 'invalid_request' using errcode='22023'; end if;
  select * into room from atum.conversations where id=target_conversation_id for update;
  if explicit_target is not null and (jsonb_typeof(explicit_target)<>'object' or jsonb_typeof(explicit_target->'target')<>'object'
    or jsonb_typeof(explicit_target->'revision')<>'number' or (explicit_target->>'revision')::bigint<>room.audience_revision
    or explicit_target#>>'{target,type}' not in ('specialist','assistant') or coalesce(explicit_target#>>'{target,id}','')='') then
    raise exception 'stale_advisory_target' using errcode='40001';
  end if;
  select * into previous from atum.private_advisory_rounds where conversation_id=target_conversation_id order by created_at desc,id desc limit 1;
  if found and previous.source_message_id=target_message_id and not is_continue then
    return jsonb_build_object('conversation_id',target_conversation_id,'round_id',previous.id,'replayed',true);
  end if;
  if not is_continue and exists(select 1 from atum.messages later where later.conversation_id=target_conversation_id
    and later.sender_type='user' and later.recalled_at is null and (later.created_at>source.created_at or (later.created_at=source.created_at and later.id>source.id))) then
    raise exception 'round_conflict' using errcode='40001';
  end if;
  -- New owner input cancels publication for every earlier unfinished pass.
  if not is_continue then
    update atum.private_advisory_rounds set status='stopped',completed_at=clock_timestamp() where conversation_id=target_conversation_id and status='running';
    update atum.private_advisory_turn_jobs set status='cancelled',lease_token=null,lease_expires_at=null,last_error_code='new_owner_input'
      where conversation_id=target_conversation_id and status in ('queued','running');
  end if;
  select coalesce(max(pass),0)+1 into current_pass from atum.private_advisory_rounds where conversation_id=target_conversation_id;
  insert into atum.private_advisory_rounds(conversation_id,owner_user_id,source_message_id,audience_revision,pass)
    values(target_conversation_id,actor_user_id,target_message_id,room.audience_revision,current_pass) returning id into round_id;
  for advisor in select * from atum.private_advisory_advisors a where a.conversation_id=target_conversation_id and a.removed_at is null
    and (explicit_target is null or (a.target_type=explicit_target#>>'{target,type}' and coalesce(a.specialist_id,a.assistant_id::text)=explicit_target#>>'{target,id}'))
    order by a.target_type,coalesce(a.specialist_id,a.assistant_id::text)
  loop
    slot_number:=slot_number+1;
    if advisor.target_type='specialist' then select * into app from atum.apps where slug=advisor.specialist_id and status='active' and advisory_context_profile='atum.turn-advisory/1';
      if not found or atum.private_advisory_specialist_availability(actor_user_id,advisor.specialist_id)<>'available' then raise exception 'advisor_unavailable' using errcode='55000'; end if;
      insert into atum.private_advisory_turn_jobs(round_id,conversation_id,owner_user_id,source_message_id,audience_revision,slot,target_type,specialist_id,app_id)
        values(round_id,target_conversation_id,actor_user_id,target_message_id,room.audience_revision,slot_number,'specialist',advisor.specialist_id,app.id);
    else
      if not exists(select 1 from atum.assistants where id=advisor.assistant_id and owner_user_id=actor_user_id and status='active') then raise exception 'advisor_unavailable' using errcode='55000'; end if;
      insert into atum.private_advisory_turn_jobs(round_id,conversation_id,owner_user_id,source_message_id,audience_revision,slot,target_type,assistant_id)
        values(round_id,target_conversation_id,actor_user_id,target_message_id,room.audience_revision,slot_number,'assistant',advisor.assistant_id);
    end if;
  end loop;
  if slot_number=0 then raise exception 'advisor_unavailable' using errcode='55000'; end if;
  return jsonb_build_object('conversation_id',target_conversation_id,'round_id',round_id,'replayed',false);
end; $$;

-- The advisory send is one transaction: a committed owner message always has
-- its recoverable round, including an offline replay of the same message id.
create function atum.desktop_send_private_advisory_message(
  actor_user_id uuid, target_conversation_id uuid, requested_client_message_id uuid,
  message_content text, message_locale text, target_reply_to_message_id uuid,
  normalized_request_fingerprint text, explicit_target jsonb default null
)
returns jsonb language plpgsql security definer set search_path='' as $$
declare sent jsonb; round_result jsonb; sent_message_id uuid;
begin
  perform atum_private.private_advisory_assert_owner(actor_user_id,target_conversation_id);
  -- Preserve ordinary in-room reply threading.  The shared send primitive
  -- validates that this target is a current message in the same meeting.
  sent:=atum.desktop_send_message(actor_user_id,target_conversation_id,requested_client_message_id,
    message_content,message_locale,target_reply_to_message_id,'{}'::uuid[],normalized_request_fingerprint);
  sent_message_id:=(sent#>>'{message,id}')::uuid;
  if sent_message_id is null then raise exception 'private_advisory_message_missing' using errcode='55000'; end if;
  round_result:=atum.private_advisory_enqueue_round(actor_user_id,target_conversation_id,sent_message_id,explicit_target,false);
  return sent || jsonb_build_object('round_id',round_result->>'round_id');
end; $$;

create function atum.private_advisory_control_round(actor_user_id uuid,target_conversation_id uuid,action text,expected_round_id uuid,expected_audience_revision bigint,client_operation_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare room atum.conversations%rowtype; round_row atum.private_advisory_rounds%rowtype; replay jsonb; next_round uuid;
begin
  if action not in ('stop','continue') then raise exception 'invalid_request' using errcode='22023'; end if;
  perform atum_private.private_advisory_assert_owner(actor_user_id,target_conversation_id);
  select * into room from atum.conversations where id=target_conversation_id for update;
  if room.audience_revision<>expected_audience_revision then raise exception 'audience_revision_conflict' using errcode='40001'; end if;
  select * into round_row from atum.private_advisory_rounds where id=expected_round_id and conversation_id=target_conversation_id for update;
  if not found then raise exception 'round_conflict' using errcode='40001'; end if;
  if round_row.id is distinct from (select id from atum.private_advisory_rounds where conversation_id=target_conversation_id order by created_at desc,id desc limit 1) then
    raise exception 'round_conflict' using errcode='40001';
  end if;
  replay:=atum.group_operation_replay(actor_user_id,client_operation_id,'private_advisory_'||action,jsonb_build_object('conversation_id',target_conversation_id,'round_id',expected_round_id,'audience_revision',expected_audience_revision));
  if replay is not null then return replay; end if;
  if action='stop' then
    if round_row.status='running' then update atum.private_advisory_rounds set status='stopped',completed_at=clock_timestamp() where id=round_row.id; end if;
    update atum.private_advisory_turn_jobs set status='cancelled',lease_token=null,lease_expires_at=null,last_error_code='owner_stopped'
      where round_id=round_row.id and status in ('queued','running');
    return atum.group_operation_commit(actor_user_id,client_operation_id,'private_advisory_stop',jsonb_build_object('conversation_id',target_conversation_id,'round_id',expected_round_id,'audience_revision',expected_audience_revision),jsonb_build_object('conversation_id',target_conversation_id,'round_id',round_row.id,'replayed',false));
  end if;
  if round_row.status not in ('completed','stopped','failed') then raise exception 'round_conflict' using errcode='40001'; end if;
  -- Continue makes a fresh bounded pass from the same owner message, and only
  -- if no newer owner message has already replaced the meeting's intent.
  if exists(select 1 from atum.messages later where later.conversation_id=target_conversation_id and later.sender_type='user'
    and later.created_at>round_row.created_at and later.recalled_at is null) then raise exception 'round_conflict' using errcode='40001'; end if;
  next_round:=(atum.private_advisory_enqueue_round(actor_user_id,target_conversation_id,round_row.source_message_id,null,true)->>'round_id')::uuid;
  return atum.group_operation_commit(actor_user_id,client_operation_id,'private_advisory_continue',jsonb_build_object('conversation_id',target_conversation_id,'round_id',expected_round_id,'audience_revision',expected_audience_revision),jsonb_build_object('conversation_id',target_conversation_id,'round_id',next_round,'replayed',false));
end; $$;

create function atum_private.reclaim_expired_private_advisory_leases()
returns void language plpgsql security definer set search_path='' as $$
begin
  update atum.private_advisory_turn_jobs set status='failed',lease_token=null,lease_expires_at=null,last_error_code='lease_expired',updated_at=clock_timestamp()
    where status='running' and lease_expires_at<=clock_timestamp() and attempts>=3;
  update atum.private_advisory_turn_jobs set status='queued',lease_token=null,lease_expires_at=null,last_error_code='lease_expired',updated_at=clock_timestamp()
    where status='running' and lease_expires_at<=clock_timestamp() and attempts<3;
  update atum.private_advisory_rounds r set status='failed',completed_at=clock_timestamp()
    where r.status='running' and not exists(select 1 from atum.private_advisory_turn_jobs j where j.round_id=r.id and j.status in ('queued','running'));
end; $$;

create function atum.claim_private_advisory_turn_jobs(batch_size integer default 1,lease_seconds integer default 150)
returns setof atum.private_advisory_turn_jobs language plpgsql security definer set search_path='' as $$
declare candidate atum.private_advisory_turn_jobs%rowtype; claimed integer:=0;
begin
  perform atum_private.reclaim_expired_private_advisory_leases();
  for candidate in select j.* from atum.private_advisory_turn_jobs j join atum.private_advisory_rounds r on r.id=j.round_id
    join atum.conversations c on c.id=j.conversation_id where j.status='queued' and r.status='running' and c.context_mode='private_advisory'
      and c.audience_revision=j.audience_revision and not exists(select 1 from atum.private_advisory_turn_jobs earlier where earlier.round_id=j.round_id and earlier.slot<j.slot and earlier.status not in ('completed','cancelled','failed'))
    order by j.created_at,j.slot for update of j skip locked limit greatest(1,least(coalesce(batch_size,1),8))
  loop
    update atum.private_advisory_turn_jobs set status='running',attempts=attempts+1,lease_token=gen_random_uuid(),lease_expires_at=clock_timestamp()+make_interval(secs=>greatest(30,least(coalesce(lease_seconds,150),300))),updated_at=clock_timestamp() where id=candidate.id returning * into candidate;
    return next candidate; claimed:=claimed+1; exit when claimed>=greatest(1,least(coalesce(batch_size,1),8));
  end loop;
end; $$;

-- Remote providers are the only jobs drained by the service cron.  Assistant
-- identities remain claimable only by their owner-bearing desktop runner.
create function atum.claim_private_advisory_specialist_jobs(
  batch_size integer default 1, lease_seconds integer default 150,
  requested_owner_user_id uuid default null, requested_conversation_id uuid default null
)
returns setof atum.private_advisory_turn_jobs language plpgsql security definer set search_path='' as $$
declare candidate atum.private_advisory_turn_jobs%rowtype; claimed integer:=0;
begin
  perform atum_private.reclaim_expired_private_advisory_leases();
  -- Cron retains the two-argument global form.  An immediate desktop drain
  -- supplies both scope filters, so it cannot claim another owner's work.
  for candidate in select j.* from atum.private_advisory_turn_jobs j join atum.private_advisory_rounds r on r.id=j.round_id
    join atum.conversations c on c.id=j.conversation_id where j.target_type='specialist' and j.status='queued' and r.status='running' and c.context_mode='private_advisory'
      and c.audience_revision=j.audience_revision
      and (requested_owner_user_id is null or j.owner_user_id=requested_owner_user_id)
      and (requested_conversation_id is null or j.conversation_id=requested_conversation_id)
      and not exists(select 1 from atum.private_advisory_turn_jobs earlier where earlier.round_id=j.round_id and earlier.slot<j.slot and earlier.status not in ('completed','cancelled','failed'))
    order by j.created_at,j.slot for update of j skip locked limit greatest(1,least(coalesce(batch_size,1),8))
  loop
    update atum.private_advisory_turn_jobs set status='running',attempts=attempts+1,lease_token=gen_random_uuid(),lease_expires_at=clock_timestamp()+make_interval(secs=>greatest(30,least(coalesce(lease_seconds,150),300))),updated_at=clock_timestamp() where id=candidate.id returning * into candidate;
    return next candidate; claimed:=claimed+1; exit when claimed>=greatest(1,least(coalesce(batch_size,1),8));
  end loop;
end; $$;

create function atum.claim_private_advisory_owner_job(actor_user_id uuid,lease_seconds integer default 150)
returns atum.private_advisory_turn_jobs language plpgsql security definer set search_path='' as $$
declare candidate atum.private_advisory_turn_jobs%rowtype;
begin
  perform atum_private.reclaim_expired_private_advisory_leases();
  perform atum.group_assert_actor(actor_user_id);
  select j.* into candidate from atum.private_advisory_turn_jobs j join atum.private_advisory_rounds r on r.id=j.round_id join atum.conversations c on c.id=j.conversation_id
    where j.owner_user_id=actor_user_id and j.target_type='assistant' and j.status='queued' and r.status='running' and c.context_mode='private_advisory' and c.audience_revision=j.audience_revision
      and not exists(select 1 from atum.private_advisory_turn_jobs earlier where earlier.round_id=j.round_id and earlier.slot<j.slot and earlier.status not in ('completed','cancelled','failed'))
    order by j.created_at,j.slot for update of j skip locked limit 1;
  if not found then return null; end if;
  update atum.private_advisory_turn_jobs set status='running',attempts=attempts+1,lease_token=gen_random_uuid(),lease_expires_at=clock_timestamp()+make_interval(secs=>greatest(30,least(coalesce(lease_seconds,150),300))),updated_at=clock_timestamp() where id=candidate.id returning * into candidate;
  return candidate;
end; $$;

create function atum.heartbeat_private_advisory_turn_job(target_job_id uuid,target_lease_token uuid,lease_seconds integer default 150)
returns jsonb language plpgsql security definer set search_path='' as $$
declare job atum.private_advisory_turn_jobs%rowtype;
begin
  select * into job from atum.private_advisory_turn_jobs where id=target_job_id for update;
  if not found or job.status<>'running' or job.lease_token is distinct from target_lease_token or job.lease_expires_at<=clock_timestamp() then return null; end if;
  update atum.private_advisory_turn_jobs set lease_expires_at=clock_timestamp()+make_interval(secs=>greatest(30,least(coalesce(lease_seconds,150),300))),updated_at=clock_timestamp() where id=job.id returning * into job;
  return jsonb_build_object('state','running','lease_expires_at',job.lease_expires_at,'next_heartbeat_seconds',30);
end; $$;

create function atum.fail_private_advisory_turn_job(target_job_id uuid,target_lease_token uuid,error_code text,retryable boolean)
returns jsonb language plpgsql security definer set search_path='' as $$
declare job atum.private_advisory_turn_jobs%rowtype; terminal boolean;
begin
  select * into job from atum.private_advisory_turn_jobs where id=target_job_id for update;
  if not found or job.status<>'running' or job.lease_token is distinct from target_lease_token or job.lease_expires_at<=clock_timestamp() then return null; end if;
  terminal:=not coalesce(retryable,false) or job.attempts>=3;
  update atum.private_advisory_turn_jobs set status=case when terminal then 'failed' else 'queued' end,lease_token=null,lease_expires_at=null,last_error_code=left(coalesce(error_code,'provider_failed'),64),updated_at=clock_timestamp() where id=job.id;
  update atum.private_advisory_rounds r set status='failed',completed_at=clock_timestamp() where r.id=job.round_id and terminal and not exists(select 1 from atum.private_advisory_turn_jobs j where j.round_id=r.id and j.status in ('queued','running'));
  return jsonb_build_object('state',case when terminal then 'failed' else 'queued' end);
end; $$;

create function atum.preflight_private_advisory_turn_job(target_job_id uuid,target_lease_token uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare job atum.private_advisory_turn_jobs%rowtype; room atum.conversations%rowtype; source atum.messages%rowtype;
  room_id uuid; link_state jsonb; transcript jsonb; watermark jsonb; invalidations jsonb:='[]'::jsonb;
begin
  -- Read only the room id first, then acquire the shared room lock before
  -- locking the job.  Control and roster operations use this same order.
  select conversation_id into room_id from atum.private_advisory_turn_jobs where id=target_job_id;
  if not found then return null; end if;
  perform atum.lock_group_conversation(room_id);
  select * into job from atum.private_advisory_turn_jobs where id=target_job_id for update;
  if not found or job.status<>'running' or job.lease_token is distinct from target_lease_token or job.lease_expires_at<=clock_timestamp() then return null; end if;
  select * into room from atum.conversations where id=job.conversation_id for update;
  if room.context_mode<>'private_advisory' or room.retired_at is not null or room.audience_revision<>job.audience_revision
    or not exists(select 1 from atum.private_advisory_advisors a where a.conversation_id=job.conversation_id and a.removed_at is null
      and a.target_type=job.target_type and coalesce(a.specialist_id,a.assistant_id::text)=coalesce(job.specialist_id,job.assistant_id::text)) then
    update atum.private_advisory_turn_jobs set status='cancelled',lease_token=null,lease_expires_at=null,last_error_code='audience_changed',updated_at=clock_timestamp() where id=job.id;
    return null;
  end if;
  select * into source from atum.messages where id=job.source_message_id and recalled_at is null;
  if not found then update atum.private_advisory_turn_jobs set status='cancelled',lease_token=null,lease_expires_at=null,last_error_code='source_recalled',updated_at=clock_timestamp() where id=job.id; return null; end if;
  if job.target_type='specialist' then
    link_state:=atum_private.app_link_state(job.owner_user_id,job.app_id);
    if link_state->>'state'<>'linked' then update atum.private_advisory_turn_jobs set status='cancelled',lease_token=null,lease_expires_at=null,last_error_code='link_changed',updated_at=clock_timestamp() where id=job.id; return null; end if;
  end if;
  -- A retry sends the immutable canonical envelope frozen by the dispatcher.
  -- The audience/link/source fences above remain live on every retry.
  if job.request_snapshot is not null then return job.request_snapshot; end if;
  select coalesce(jsonb_agg(row_value order by (row_value->>'sequence')::bigint),'[]'::jsonb) into transcript
    from (select jsonb_build_object('id',m.id,'version',m.version,'sequence',row_number() over(order by m.created_at,m.id),
      'speaker',jsonb_build_object('kind',case when m.sender_type='user' then 'owner' else m.sender_type::text end,'id',m.sender_id),'text',atum_private.private_advisory_context_text(m.content)) row_value
      from (select * from (select m.*,sum(char_length(m.content)) over(order by m.created_at desc,m.id desc) as context_chars
        from atum.messages m where m.conversation_id=job.conversation_id and m.recalled_at is null order by m.created_at desc,m.id desc limit 80) newest
        where context_chars<=120000 order by created_at,id) m) current_window;
  if transcript='[]'::jsonb then return null; end if;
  watermark:=jsonb_build_object('sequence',((transcript->(jsonb_array_length(transcript)-1))->>'sequence')::bigint,
    'message_id',(transcript->(jsonb_array_length(transcript)-1))->>'id');
  select coalesce(jsonb_agg(jsonb_build_object('message_id',i.message_id,'version',i.version,'kind',i.kind) order by i.context_revision,i.message_id),'[]'::jsonb) into invalidations
    from (select * from atum_private.private_advisory_context_invalidations where conversation_id=job.conversation_id and context_revision<=room.advisory_context_revision order by context_revision desc,message_id desc limit 80) i;
  return jsonb_build_object('job_id',job.id,'turn_id',job.id,'conversation_id',job.conversation_id,'source_message_id',job.source_message_id,
    'request',jsonb_build_object('message_id',source.id,'text',source.content,'locale',coalesce(source.metadata->>'locale','en')),
    'round',jsonb_build_object('id',job.round_id,'slot',job.slot),'audience_revision',job.audience_revision,
    'target',jsonb_build_object('type',job.target_type,'id',coalesce(job.specialist_id,job.assistant_id::text)),
    'subject',case when job.target_type='specialist' then jsonb_build_object('subject_id',link_state->>'pairwise_subject','installation_id',link_state->>'installation_id','link_epoch',(link_state->>'link_epoch')::integer,'locale',coalesce(source.metadata->>'locale','en'),'display_name',coalesce((select display_name from atum.handles where user_id=job.owner_user_id),'Owner')) else null end,
    'context',jsonb_build_object('mode','private_advisory','conversation_id',job.conversation_id,
      'audience_revision',job.audience_revision,'advisor',jsonb_build_object('kind',job.target_type,
        'id',coalesce(job.specialist_id,job.assistant_id::text)),
      'context_revision',room.advisory_context_revision,'invalidations',invalidations,'messages',transcript,'watermark',watermark));
end; $$;

create function atum.freeze_private_advisory_turn_request(target_job_id uuid,target_lease_token uuid,request_payload jsonb,request_digest text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare job atum.private_advisory_turn_jobs%rowtype;
begin
  select * into job from atum.private_advisory_turn_jobs where id=target_job_id for update;
  if not found or job.status<>'running' or job.lease_token is distinct from target_lease_token or job.lease_expires_at<=clock_timestamp() then return null; end if;
  if job.request_snapshot is not null then return job.request_snapshot; end if;
  if request_payload is null or jsonb_typeof(request_payload)<>'object' or request_digest !~ '^[0-9a-f]{64}$'
    or octet_length(request_payload::text)>2000000 then raise exception 'invalid_advisory_request_snapshot' using errcode='22023'; end if;
  update atum.private_advisory_turn_jobs set request_snapshot=request_payload,request_digest=request_digest,updated_at=clock_timestamp() where id=job.id;
  return request_payload;
end; $$;

create function atum.persist_private_advisory_turn_reply(target_job_id uuid,target_lease_token uuid,target_reply_id uuid,reply_text text,resource_refs jsonb default '[]'::jsonb)
returns jsonb language plpgsql security definer set search_path='' as $$
declare job atum.private_advisory_turn_jobs%rowtype; sender text; room_id uuid;
begin
  -- Persist inserts a message whose safety/context triggers lock the room.
  -- Lock it first so concurrent Stop/remove cannot form a job/room cycle.
  select conversation_id into room_id from atum.private_advisory_turn_jobs where id=target_job_id;
  if not found then return null; end if;
  perform atum.lock_group_conversation(room_id);
  select * into job from atum.private_advisory_turn_jobs where id=target_job_id for update;
  if not found then return null; end if;
  if job.status='completed' then return jsonb_build_object('state','completed','reply_id',job.terminal_reply_id,'deduplicated',true); end if;
  if job.status<>'running' or job.lease_token is distinct from target_lease_token or job.lease_expires_at<=clock_timestamp() then return null; end if;
  if target_reply_id is null or reply_text is null or char_length(btrim(reply_text)) not between 1 and 50000 then raise exception 'invalid_reply' using errcode='22023'; end if;
  if resource_refs is null or jsonb_typeof(resource_refs)<>'array' or jsonb_array_length(resource_refs)>16 then raise exception 'invalid_resource_refs' using errcode='22023'; end if;
  if exists(select 1 from jsonb_array_elements(resource_refs) reference where jsonb_typeof(reference.value)<>'object'
    or jsonb_typeof(reference.value->'kind') is distinct from 'string' or reference.value->>'kind'<>'artifact'
    or jsonb_typeof(reference.value->'resource_id') is distinct from 'string' or char_length(reference.value->>'resource_id') not between 1 and 200
    or jsonb_typeof(reference.value->'type') is distinct from 'string' or char_length(reference.value->>'type') not between 1 and 100
    or jsonb_typeof(reference.value->'title') is distinct from 'string' or char_length(reference.value->>'title') not between 1 and 500
    or jsonb_typeof(reference.value->'status') is distinct from 'string' or reference.value->>'status' not in ('generating','ready')) then raise exception 'invalid_resource_ref' using errcode='22023'; end if;
  if (select count(*)<>count(distinct reference.value->>'resource_id') from jsonb_array_elements(resource_refs) reference) then raise exception 'duplicate_resource_ref' using errcode='22023'; end if;
  sender:=coalesce(job.specialist_id,job.assistant_id::text);
  insert into atum.messages(id,conversation_id,sender_type,sender_id,content,reply_to_message_id,metadata)
    values(target_reply_id,job.conversation_id,job.target_type::atum.message_sender_type,sender,btrim(reply_text),job.source_message_id,jsonb_build_object('private_advisory_job_id',job.id,'turn_id',job.id,'resource_refs',resource_refs));
  update atum.private_advisory_turn_jobs set status='completed',terminal_reply_id=target_reply_id,lease_token=null,lease_expires_at=null,updated_at=clock_timestamp() where id=job.id;
  update atum.private_advisory_rounds r set status='completed',completed_at=clock_timestamp() where r.id=job.round_id and not exists(select 1 from atum.private_advisory_turn_jobs j where j.round_id=r.id and j.status in ('queued','running'));
  return jsonb_build_object('state','completed','reply_id',target_reply_id,'deduplicated',false);
end; $$;

-- Extend the G4 provenance check only for the new immutable private mode.
-- Ordinary group and anonymous safety logic stays on the existing path.
create or replace function atum.enforce_message_safety()
returns trigger language plpgsql security definer set search_path='' as $$
declare advisory atum.private_advisory_turn_jobs%rowtype; addressed atum.addressed_turn_jobs%rowtype;
  sender_user_id uuid; peer_user_ids uuid[]; peer_user_id uuid; target_mode atum.conversation_mode;
  user_participant_count integer; specialist_participant_count integer; anonymous_settings_count integer;
begin
  if atum.is_private_advisory_conversation(new.conversation_id) and tg_op='INSERT' then
    perform atum.lock_group_conversation(new.conversation_id);
    if new.forwarded_from_message_id is not null or new.kind<>'text' or new.payload is not null then raise exception 'group_media_unavailable' using errcode='55000'; end if;
    if new.sender_type='user' then perform atum_private.private_advisory_assert_owner(new.sender_id::uuid,new.conversation_id); return new; end if;
    select * into advisory from atum.private_advisory_turn_jobs j where j.id::text=new.metadata->>'private_advisory_job_id'
      and j.conversation_id=new.conversation_id and j.status='running' and j.lease_token is not null and j.lease_expires_at>clock_timestamp()
      and j.target_type=new.sender_type::text and coalesce(j.specialist_id,j.assistant_id::text)=new.sender_id and j.source_message_id=new.reply_to_message_id;
    if not found then raise exception 'private_advisory_delivery_unavailable' using errcode='55000'; end if;
    return new;
  end if;
  if atum.is_group_conversation(new.conversation_id) and tg_op='INSERT' then
    perform atum.lock_group_conversation(new.conversation_id);
    if new.forwarded_from_message_id is not null or new.kind<>'text' or new.payload is not null then raise exception 'group_media_unavailable' using errcode='55000'; end if;
    if new.sender_type='user' then perform atum.group_assert_writable(new.sender_id::uuid,new.conversation_id); return new; end if;
    select * into addressed from atum.addressed_turn_jobs j where j.id::text=new.metadata->>'addressed_job_id' and j.conversation_id=new.conversation_id and j.status='processing'
      and j.lease_token is not null and j.lease_expires_at>clock_timestamp() and j.actor_membership_epoch is not null and j.target_type=new.sender_type::text
      and coalesce(j.assistant_id::text,j.specialist_id)=new.sender_id and j.source_message_id=new.reply_to_message_id;
    if not found or not atum_private.addressed_job_valid(addressed) then raise exception 'group_target_delivery_unavailable' using errcode='55000'; end if;
    return new;
  end if;
  if new.forwarded_from_message_id is not null and exists(select 1 from atum.messages m where m.id=new.forwarded_from_message_id and atum.is_group_conversation(m.conversation_id)) then raise exception 'group_forward_unavailable' using errcode='55000'; end if;
  select mode into target_mode from atum.conversations where id=new.conversation_id;
  if target_mode is null then raise exception 'conversation not found' using errcode='23503'; end if;
  if tg_op='UPDATE' and target_mode='normal' then return new; end if;
  if target_mode='anonymous' and new.sender_type<>'user' then raise exception 'anonymous conversations do not allow AI or specialist messages' using errcode='22023'; end if;
  if new.sender_type<>'user' then return new; end if;
  if new.sender_id !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' then raise exception 'invalid user sender' using errcode='22023'; end if;
  sender_user_id:=new.sender_id::uuid;
  if not exists(select 1 from atum.conversation_participants p where p.conversation_id=new.conversation_id and p.participant_type='user' and p.user_id=sender_user_id) then raise exception 'message sender is not a participant' using errcode='42501'; end if;
  select coalesce(array_agg(p.user_id order by p.user_id),'{}'::uuid[]) into peer_user_ids from atum.conversation_participants p where p.conversation_id=new.conversation_id and p.participant_type='user' and p.user_id<>sender_user_id;
  foreach peer_user_id in array peer_user_ids loop perform pg_advisory_xact_lock(hashtextextended(least(sender_user_id::text,peer_user_id::text)||':'||greatest(sender_user_id::text,peer_user_id::text),0)); end loop;
  if atum.conversation_has_block(new.conversation_id,sender_user_id) then raise exception 'interaction_blocked' using errcode='P0001'; end if;
  if new.forwarded_from_message_id is not null and exists(select 1 from atum.messages m join atum.conversations c on c.id=m.conversation_id where m.id=new.forwarded_from_message_id and c.mode='anonymous') then raise exception 'anonymous messages cannot leave their conversation' using errcode='22023'; end if;
  if target_mode='anonymous' then
    select count(*) filter(where p.participant_type='user'),count(*) filter(where p.participant_type='specialist') into user_participant_count,specialist_participant_count from atum.conversation_participants p where p.conversation_id=new.conversation_id;
    select count(*) into anonymous_settings_count from atum.conversation_participant_settings s where s.conversation_id=new.conversation_id and s.anon_key is not null;
    if user_participant_count<>2 or specialist_participant_count<>0 or anonymous_settings_count<>2 or new.kind<>'text' or new.payload is not null or new.forwarded_from_message_id is not null or coalesce(new.metadata,'{}'::jsonb)-'client_message_id'-'locale'<>'{}'::jsonb then raise exception 'invalid anonymous message' using errcode='22023'; end if;
  end if;
  return new;
end; $$;

create function atum.desktop_private_advisory_capabilities(actor_user_id uuid)
returns jsonb language sql stable security definer set search_path='' as $$
  select jsonb_build_object('contract','atum.private-advisory/1',
    'enabled',coalesce((select enabled from atum_private.private_advisory_runtime_settings where singleton),false),
    'advisor_limit',8,
    'advisor_catalog',coalesce((select jsonb_agg(entry order by display_name,target_id) from (
      select a.display_name,a.slug target_id,jsonb_build_object('target',jsonb_build_object('type','specialist','id',a.slug),'display_name',a.display_name,'avatar',coalesce(a.room_avatar,''),'availability',atum.private_advisory_specialist_availability(actor_user_id,a.slug)) entry
        from atum.apps a where a.status='active' and a.advisory_context_profile='atum.turn-advisory/1'
      union all
      select assistant.display_name,assistant.id::text,jsonb_build_object('target',jsonb_build_object('type','assistant','id',assistant.id),'display_name',assistant.display_name,'avatar',coalesce(assistant.avatar,''),'availability','available')
        from atum.assistants assistant where assistant.owner_user_id=actor_user_id and assistant.status='active'
    ) catalog),'[]'::jsonb));
$$;

create function atum.desktop_group_detail_v3(actor_user_id uuid,target_conversation_id uuid,before_created_at timestamptz default null,before_event_id uuid default null,requested_limit integer default 100)
returns jsonb language plpgsql security definer set search_path='' as $$
declare base jsonb; mode atum.conversation_context_mode; revision bigint; advisor_rows jsonb; latest jsonb;
begin
  base:=atum.desktop_group_detail_v2(actor_user_id,target_conversation_id,before_created_at,before_event_id,requested_limit);
  select context_mode,audience_revision into mode,revision from atum.conversations where id=target_conversation_id;
  if mode<>'private_advisory' then return base; end if;
  perform atum_private.private_advisory_assert_owner(actor_user_id,target_conversation_id);
  select coalesce(jsonb_agg(jsonb_build_object('target',jsonb_build_object('type',a.target_type,'id',coalesce(a.specialist_id,a.assistant_id::text)),
    'display_name',coalesce(app.display_name,assistant.display_name,a.specialist_id),'avatar',coalesce(app.room_avatar,assistant.avatar,''),
    'availability',case when a.target_type='specialist' then atum.private_advisory_specialist_availability(actor_user_id,a.specialist_id) when assistant.status='active' then 'available' else 'unavailable' end) order by a.added_at,a.id),'[]'::jsonb)
    into advisor_rows from atum.private_advisory_advisors a left join atum.apps app on app.slug=a.specialist_id left join atum.assistants assistant on assistant.id=a.assistant_id
    where a.conversation_id=target_conversation_id and a.removed_at is null;
  select jsonb_build_object('id',r.id,'status',r.status,'slots',coalesce((select jsonb_agg(jsonb_build_object('slot',j.slot,'target',jsonb_build_object('type',j.target_type,'id',coalesce(j.specialist_id,j.assistant_id::text)),'status',case j.status when 'queued' then 'queued' when 'running' then 'running' when 'completed' then 'completed' when 'cancelled' then 'cancelled' else 'failed' end) order by j.slot) from atum.private_advisory_turn_jobs j where j.round_id=r.id),'[]'::jsonb)) into latest
    from atum.private_advisory_rounds r where r.conversation_id=target_conversation_id order by r.created_at desc,r.id desc limit 1;
  return jsonb_set(base,'{group}',(base->'group')||jsonb_build_object('context_mode','private_advisory','audience_revision',revision,'advisors',advisor_rows,'latest_round',latest),true);
end; $$;

create function atum.desktop_private_advisory_mention_targets(actor_user_id uuid,target_conversation_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare revision bigint;
begin
  perform atum_private.private_advisory_assert_owner(actor_user_id,target_conversation_id);
  select audience_revision into revision from atum.conversations where id=target_conversation_id;
  return jsonb_build_object('contract','atum.addressed-mentions/1','mention_cardinality',1,'audience_revision',revision,'targets',
    coalesce((select jsonb_agg(jsonb_build_object('target',jsonb_build_object('type',a.target_type,'id',coalesce(a.specialist_id,a.assistant_id::text)),
      'revision',revision,'display_name',coalesce(app.display_name,assistant.display_name),
      'avatar',coalesce(app.room_avatar,assistant.avatar,''),'availability',case when a.target_type='specialist' then atum.private_advisory_specialist_availability(actor_user_id,a.specialist_id) when assistant.status='active' then 'available' else 'unavailable' end)
      order by a.added_at,a.id) from atum.private_advisory_advisors a
      left join atum.apps app on app.slug=a.specialist_id left join atum.assistants assistant on assistant.id=a.assistant_id
      where a.conversation_id=target_conversation_id and a.removed_at is null),'[]'::jsonb));
end; $$;

create function atum.read_private_advisory_context(requester_app_id uuid,target_conversation_id uuid,requested_subject_id text,requested_installation_id uuid,requested_link_epoch integer)
returns jsonb language plpgsql security definer set search_path='' as $$
declare room atum.conversations%rowtype; owner_link jsonb; transcript jsonb; watermark jsonb; invalidations jsonb;
begin
  select * into room from atum.conversations where id=target_conversation_id and context_mode='private_advisory' and retired_at is null;
  if not found or not exists(select 1 from atum.private_advisory_advisors a join atum.apps app on app.slug=a.specialist_id
    where a.conversation_id=target_conversation_id and a.target_type='specialist' and a.removed_at is null and app.id=requester_app_id) then return null; end if;
  owner_link:=atum_private.app_link_state(room.user_id,requester_app_id);
  if owner_link->>'state'<>'linked' or owner_link->>'pairwise_subject' is distinct from requested_subject_id
    or owner_link->>'installation_id' is distinct from requested_installation_id::text or coalesce((owner_link->>'link_epoch')::integer,0)<>requested_link_epoch then return null; end if;
  select coalesce(jsonb_agg(row_value order by (row_value->>'sequence')::bigint),'[]'::jsonb) into transcript from
    (select jsonb_build_object('id',m.id,'version',m.version,'sequence',row_number() over(order by m.created_at,m.id),'speaker',jsonb_build_object('kind',case when m.sender_type='user' then 'owner' else m.sender_type::text end,'id',m.sender_id),'text',atum_private.private_advisory_context_text(m.content)) row_value
      from (select * from (select m.*,sum(char_length(m.content)) over(order by m.created_at desc,m.id desc) as context_chars
        from atum.messages m where m.conversation_id=target_conversation_id and m.recalled_at is null order by m.created_at desc,m.id desc limit 80) newest
        where context_chars<=120000 order by created_at,id) m) current_window;
  if transcript='[]'::jsonb then return null; end if;
  watermark:=jsonb_build_object('sequence',((transcript->(jsonb_array_length(transcript)-1))->>'sequence')::bigint,
    'message_id',(transcript->(jsonb_array_length(transcript)-1))->>'id');
  select coalesce(jsonb_agg(jsonb_build_object('message_id',i.message_id,'version',i.version,'kind',i.kind) order by i.context_revision,i.message_id),'[]'::jsonb) into invalidations
    from (select * from atum_private.private_advisory_context_invalidations where conversation_id=target_conversation_id and context_revision<=room.advisory_context_revision order by context_revision desc,message_id desc limit 80) i;
  return jsonb_build_object('mode','private_advisory','conversation_id',target_conversation_id,'audience_revision',room.audience_revision,
    'advisor',jsonb_build_object('kind','specialist','id',(select slug from atum.apps where id=requester_app_id)),
    'context_revision',room.advisory_context_revision,'invalidations',invalidations,'messages',transcript,'watermark',watermark);
end; $$;

-- Owner-run assistants refresh only the attributed meeting projection. This
-- deliberately has no subject/provider-memory field.
create function atum.desktop_private_advisory_owner_context(actor_user_id uuid,target_conversation_id uuid,target_assistant_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare room atum.conversations%rowtype; transcript jsonb; watermark jsonb; invalidations jsonb;
begin
  perform atum_private.private_advisory_assert_owner(actor_user_id,target_conversation_id);
  select * into room from atum.conversations where id=target_conversation_id;
  if target_assistant_id is null or not exists(select 1 from atum.private_advisory_advisors a
    join atum.assistants assistant on assistant.id=a.assistant_id
    where a.conversation_id=target_conversation_id and a.target_type='assistant' and a.assistant_id=target_assistant_id
      and a.removed_at is null and assistant.owner_user_id=actor_user_id and assistant.status='active') then
    return null;
  end if;
  select coalesce(jsonb_agg(row_value order by (row_value->>'sequence')::bigint),'[]'::jsonb) into transcript
    from (select jsonb_build_object('id',m.id,'version',m.version,'sequence',row_number() over(order by m.created_at,m.id),'speaker',jsonb_build_object('kind',case when m.sender_type='user' then 'owner' else m.sender_type::text end,'id',m.sender_id),'text',atum_private.private_advisory_context_text(m.content)) row_value
      from (select * from (select m.*,sum(char_length(m.content)) over(order by m.created_at desc,m.id desc) as context_chars from atum.messages m where m.conversation_id=target_conversation_id and m.recalled_at is null order by m.created_at desc,m.id desc limit 80) newest where context_chars<=120000 order by created_at,id) m) current_window;
  if transcript='[]'::jsonb then return null; end if;
  watermark:=jsonb_build_object('sequence',((transcript->(jsonb_array_length(transcript)-1))->>'sequence')::bigint,
    'message_id',(transcript->(jsonb_array_length(transcript)-1))->>'id');
  select coalesce(jsonb_agg(jsonb_build_object('message_id',i.message_id,'version',i.version,'kind',i.kind) order by i.context_revision,i.message_id),'[]'::jsonb) into invalidations from (select * from atum_private.private_advisory_context_invalidations where conversation_id=target_conversation_id and context_revision<=room.advisory_context_revision order by context_revision desc,message_id desc limit 80) i;
  return jsonb_build_object('mode','private_advisory','conversation_id',target_conversation_id,
    'audience_revision',room.audience_revision,'advisor',jsonb_build_object('kind','assistant','id',target_assistant_id),
    'context_revision',room.advisory_context_revision,'invalidations',invalidations,'messages',transcript,'watermark',watermark);
end; $$;

revoke all on function atum.is_private_advisory_conversation(uuid),atum.private_advisory_specialist_availability(uuid,text),atum.create_private_advisory_conversation(uuid,text,jsonb,uuid),atum.private_advisory_mutate_advisor(uuid,uuid,text,jsonb,bigint,uuid),atum.private_advisory_enqueue_round(uuid,uuid,uuid,jsonb,boolean),atum.desktop_send_private_advisory_message(uuid,uuid,uuid,text,text,uuid,text,jsonb),atum.private_advisory_control_round(uuid,uuid,text,uuid,bigint,uuid),atum.claim_private_advisory_turn_jobs(integer,integer),atum.claim_private_advisory_specialist_jobs(integer,integer,uuid,uuid),atum.claim_private_advisory_owner_job(uuid,integer),atum.heartbeat_private_advisory_turn_job(uuid,uuid,integer),atum.preflight_private_advisory_turn_job(uuid,uuid),atum.freeze_private_advisory_turn_request(uuid,uuid,jsonb,text),atum.persist_private_advisory_turn_reply(uuid,uuid,uuid,text,jsonb),atum.fail_private_advisory_turn_job(uuid,uuid,text,boolean),atum.desktop_private_advisory_capabilities(uuid),atum.desktop_private_advisory_mention_targets(uuid,uuid),atum.desktop_group_detail_v3(uuid,uuid,timestamptz,uuid,integer),atum.read_private_advisory_context(uuid,uuid,text,uuid,integer),atum.desktop_private_advisory_owner_context(uuid,uuid,uuid) from public,anon,authenticated,service_role;
grant execute on function atum.is_private_advisory_conversation(uuid),atum.create_private_advisory_conversation(uuid,text,jsonb,uuid),atum.private_advisory_mutate_advisor(uuid,uuid,text,jsonb,bigint,uuid),atum.private_advisory_enqueue_round(uuid,uuid,uuid,jsonb,boolean),atum.desktop_send_private_advisory_message(uuid,uuid,uuid,text,text,uuid,text,jsonb),atum.private_advisory_control_round(uuid,uuid,text,uuid,bigint,uuid),atum.claim_private_advisory_specialist_jobs(integer,integer,uuid,uuid),atum.claim_private_advisory_owner_job(uuid,integer),atum.heartbeat_private_advisory_turn_job(uuid,uuid,integer),atum.preflight_private_advisory_turn_job(uuid,uuid),atum.freeze_private_advisory_turn_request(uuid,uuid,jsonb,text),atum.persist_private_advisory_turn_reply(uuid,uuid,uuid,text,jsonb),atum.fail_private_advisory_turn_job(uuid,uuid,text,boolean),atum.desktop_private_advisory_capabilities(uuid),atum.desktop_private_advisory_mention_targets(uuid,uuid),atum.desktop_group_detail_v3(uuid,uuid,timestamptz,uuid,integer),atum.read_private_advisory_context(uuid,uuid,text,uuid,integer),atum.desktop_private_advisory_owner_context(uuid,uuid,uuid) to service_role;
