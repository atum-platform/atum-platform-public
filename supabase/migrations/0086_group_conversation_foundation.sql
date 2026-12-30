-- G1: additive room identity and guarded membership lifecycle. Creation is OFF.
-- Deploy together with 0087 access integration before enabling any room writer.
create type atum.conversation_kind as enum ('direct', 'specialist', 'group');
alter table atum.conversations
  add column kind atum.conversation_kind,
  add column title text,
  add column retired_at timestamptz;
alter table atum.conversation_participants
  add column role text not null default 'member' check (role in ('owner', 'member')),
  add column left_at timestamptz,
  add column membership_epoch bigint not null default 1 check (membership_epoch >= 1);

create table atum_private.group_runtime_settings (
  singleton boolean primary key default true check (singleton),
  creation_enabled boolean not null default false
);
insert into atum_private.group_runtime_settings (singleton) values (true);
alter table atum_private.group_runtime_settings enable row level security;
revoke all on atum_private.group_runtime_settings from public, anon, authenticated, service_role;

-- Public identity snapshots preserve event attribution after an account is
-- deleted. As with message sender IDs, historical subject IDs are not live FKs.
create table atum.conversation_membership_events (
  id uuid primary key default gen_random_uuid(),
  conversation_id uuid not null references atum.conversations(id) on delete cascade,
  actor_user_id uuid,
  subject_user_id uuid,
  specialist text,
  kind text not null check (kind in ('created', 'member_added', 'member_removed',
    'member_left', 'owner_transferred', 'renamed', 'retired', 'account_deleted')),
  created_at timestamptz not null default clock_timestamp(),
  identity_snapshot jsonb not null default '{}'::jsonb check (jsonb_typeof(identity_snapshot) = 'object'),
  check (subject_user_id is null or specialist is null)
);
create index conversation_membership_events_order_idx
  on atum.conversation_membership_events(conversation_id, created_at, id);
create index conversation_active_members_idx
  on atum.conversation_participants(conversation_id, user_id) where left_at is null;
create unique index conversation_group_active_owner_unique
  on atum.conversation_participants(conversation_id) where role = 'owner' and left_at is null;
alter table atum.conversation_membership_events enable row level security;
revoke all on atum.conversation_membership_events from public, anon, authenticated;
grant select on atum.conversation_membership_events to authenticated;
grant all on atum.conversation_membership_events to service_role;
create policy "active members read room events" on atum.conversation_membership_events
  for select to authenticated using (atum.is_conversation_participant(conversation_id));

create function atum.is_active_conversation_member(actor_user_id uuid, target_conversation_id uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from atum.conversation_participants p
    where p.conversation_id = target_conversation_id and p.participant_type = 'user'
      and p.user_id = actor_user_id and p.left_at is null);
$$;

create function atum.lock_group_conversation(target_conversation_id uuid)
returns void language plpgsql security definer set search_path = '' as $$
begin
  if exists (select 1 from atum.conversations c where c.id = target_conversation_id and c.kind = 'group') then
    -- Every member is a sync-ledger FK recipient, not just the actor. Auth
    -- deletion already owns its auth row before entering this helper. NOWAIT
    -- prevents a row/room cycle (including two simultaneous deletions); callers
    -- retry the entire transaction rather than publishing partial work.
    perform account_row.id from auth.users account_row
      join atum.conversation_participants member on member.user_id = account_row.id
      where member.conversation_id = target_conversation_id and member.left_at is null
        and member.participant_type = 'user'
      order by account_row.id for key share of account_row nowait;
    perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(
      'atum.group-room:' || target_conversation_id::text, 0));
    -- Admission may have committed while this transaction waited for the room.
    -- Pin its additional recipients without waiting while owning the room.
    perform account_row.id from auth.users account_row
      join atum.conversation_participants member on member.user_id = account_row.id
      where member.conversation_id = target_conversation_id and member.left_at is null
        and member.participant_type = 'user'
      order by account_row.id for key share of account_row nowait;
  end if;
exception when lock_not_available then
  raise exception 'temporarily_unavailable' using errcode = '40001', detail = 'group_membership_changing';
end; $$;

-- Legacy creation functions omit kind. This server trigger assigns their
-- compatible identity; group callers must explicitly request the group kind.
create function atum.enforce_conversation_kind()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if tg_op = 'INSERT' then
    if new.kind is null then
      new.kind := case when new.specialist is null then 'direct'::atum.conversation_kind else 'specialist'::atum.conversation_kind end;
    end if;
    if new.kind = 'group' and not coalesce((select creation_enabled from atum_private.group_runtime_settings where singleton), false) then
      raise exception 'group_creation_disabled' using errcode = '55000';
    end if;
  elsif old.kind is not null and new.kind is distinct from old.kind then
    raise exception 'conversation_kind_immutable' using errcode = '42501';
  end if;
  if new.kind = 'group' and tg_op = 'UPDATE' and new.user_id is distinct from old.user_id and new.user_id is not null then
    raise exception 'conversation_creator_immutable' using errcode = '42501';
  end if;
  return new;
end; $$;
create trigger conversations_enforce_kind before insert or update on atum.conversations
  for each row execute function atum.enforce_conversation_kind();

-- Adding identity metadata must preserve legacy roster timestamps.
alter table atum.conversations disable trigger conversations_set_updated_at;
update atum.conversations set kind = case when specialist is null then 'direct'::atum.conversation_kind else 'specialist'::atum.conversation_kind end;
alter table atum.conversations enable trigger conversations_set_updated_at;
create or replace function atum.ensure_direct_conversation(owner_id uuid, contact_id uuid)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  result_id uuid;
  owner_name text;
  contact_name text;
begin
  if owner_id = contact_id then raise exception 'cannot create a conversation with self'; end if;
  if atum.is_blocked_between(owner_id, contact_id) then
    raise exception 'interaction_blocked' using errcode = 'P0001';
  end if;

  perform pg_advisory_xact_lock(hashtextextended(
    least(owner_id::text, contact_id::text) || ':' || greatest(owner_id::text, contact_id::text), 0
  ));

  -- Recheck after the pair lock so a concurrent block cannot race creation.
  if atum.is_blocked_between(owner_id, contact_id) then
    raise exception 'interaction_blocked' using errcode = 'P0001';
  end if;

  select cp1.conversation_id into result_id
  from atum.conversation_participants cp1
  join atum.conversation_participants cp2 on cp2.conversation_id = cp1.conversation_id
  join atum.conversations conversation on conversation.id = cp1.conversation_id
  where cp1.user_id = owner_id
    and cp2.user_id = contact_id
    and conversation.mode = 'normal' and conversation.kind = 'direct'
    and not exists (
      select 1 from atum.conversation_participants extra
      where extra.conversation_id = cp1.conversation_id and extra.id not in (cp1.id, cp2.id)
    )
  limit 1;

  if result_id is null then
    select display_name into owner_name from atum.handles where user_id = owner_id;
    select display_name into contact_name from atum.handles where user_id = contact_id;
    insert into atum.conversations (user_id, kind) values (owner_id, 'direct') returning id into result_id;
    insert into atum.conversation_participants
      (conversation_id, participant_type, user_id, display_name)
    values (result_id, 'user', owner_id, owner_name), (result_id, 'user', contact_id, contact_name);
  end if;
  return result_id;
end;
$$;

create or replace function atum.ensure_specialist_conversation(
  owner_id uuid,
  specialist_id text,
  specialist_name text
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  result_id uuid;
  owner_name text;
begin
  if nullif(trim(specialist_id), '') is null then
    raise exception 'specialist id is required';
  end if;

  insert into atum.conversations (user_id, specialist, kind)
  values (owner_id, lower(trim(specialist_id)), 'specialist')
  on conflict (user_id, specialist) where specialist is not null do nothing
  returning id into result_id;

  if result_id is null then
    select id into result_id
    from atum.conversations
    where user_id = owner_id
      and specialist = lower(trim(specialist_id));
  end if;

  select display_name into owner_name
  from atum.handles
  where user_id = owner_id;

  insert into atum.conversation_participants
    (conversation_id, participant_type, user_id, display_name)
  values (result_id, 'user', owner_id, owner_name)
  on conflict (conversation_id, user_id, specialist) do nothing;

  insert into atum.conversation_participants
    (conversation_id, participant_type, specialist, display_name)
  values (result_id, 'specialist', lower(trim(specialist_id)), specialist_name)
  on conflict (conversation_id, user_id, specialist) do nothing;

  return result_id;
end;
$$;

create or replace function atum.create_provider_anonymous_conversation(
  source_app_id uuid,
  source_credential_id uuid,
  request_idempotency_key text,
  request_external_ref_type text,
  request_external_ref_id text,
  first_user uuid,
  second_user uuid,
  request_policy_id text,
  request_occurred_at timestamptz,
  request_fingerprint text
)
returns table (
  result_status text,
  result_event_id uuid,
  result_conversation_id uuid,
  result_created_at timestamptz,
  result_retry_after_seconds integer
)
language plpgsql
security definer
set search_path = ''
as $$
declare
  normalized_idempotency_key text := btrim(coalesce(request_idempotency_key, ''));
  normalized_external_type text := btrim(coalesce(request_external_ref_type, ''));
  normalized_external_id text := btrim(coalesce(request_external_ref_id, ''));
  normalized_policy_id text := lower(btrim(coalesce(request_policy_id, '')));
  normalized_fingerprint text := lower(btrim(coalesce(request_fingerprint, '')));
  low_user uuid;
  high_user uuid;
  event_lock text;
  external_lock text;
  existing_event atum.conversation_provider_events%rowtype;
  target_policy atum.conversation_provider_policies%rowtype;
  target_profile atum.anonymous_presentation_profiles%rowtype;
  rate_verdict record;
  room_number bigint;
  room_code_value text;
  alias_entry jsonb;
  alias_key_value text;
  alias_label_value text;
  avatar_key_value text;
  source_label_value text;
  new_conversation_id uuid;
  new_event_id uuid;
  new_event_created_at timestamptz;
begin
  if not exists (
    select 1
    from atum.apps app
    where app.id = source_app_id and app.status = 'active'
  ) or not exists (
    select 1
    from atum.app_service_credentials credential
    where credential.id = source_credential_id
      and credential.app_id = source_app_id
      and credential.direction = 'app_to_platform'
      and 'conversations.write' = any(credential.scopes)
      and credential.not_before <= now()
      and (credential.expires_at is null or credential.expires_at > now())
      and credential.revoked_at is null
  ) then
    raise exception 'unauthorized_provider' using errcode = '42501';
  end if;
  if normalized_idempotency_key !~ '^[A-Za-z0-9][A-Za-z0-9._:-]{0,199}$'
     or normalized_external_type !~ '^[a-z][a-z0-9-]*(\.[a-z][a-z0-9-]*)*$'
     or char_length(normalized_external_type) > 63
     or normalized_external_id !~ '^[A-Za-z0-9][A-Za-z0-9._:-]{0,199}$'
     or normalized_policy_id !~ '^[a-z][a-z0-9-]*(\.[a-z][a-z0-9-]*)*\.v[1-9][0-9]*$'
     or char_length(normalized_policy_id) > 100
     or normalized_fingerprint !~ '^[0-9a-f]{64}$'
     or request_occurred_at is null
     or first_user is null
     or second_user is null
     or first_user = second_user then
    result_status := 'invalid_request';
    return next;
    return;
  end if;

  if first_user::text < second_user::text then
    low_user := first_user;
    high_user := second_user;
  else
    low_user := second_user;
    high_user := first_user;
  end if;

  event_lock := 'conversation-provider:' || source_app_id::text || ':idempotency:' || normalized_idempotency_key;
  external_lock := 'conversation-provider:' || source_app_id::text || ':external:' ||
    normalized_external_type || ':' || normalized_external_id;
  perform pg_advisory_xact_lock(hashtextextended(least(event_lock, external_lock), 0));
  perform pg_advisory_xact_lock(hashtextextended(greatest(event_lock, external_lock), 0));

  select * into existing_event
  from atum.conversation_provider_events event
  where event.app_id = source_app_id
    and event.idempotency_key = normalized_idempotency_key;
  if found then
    if existing_event.request_fingerprint <> normalized_fingerprint then
      result_status := 'idempotency_conflict';
      return next;
      return;
    end if;
    insert into atum.conversation_provider_audits (
      event_id, source_app_id, credential_id, idempotency_key,
      external_ref_type, external_ref_id, source_occurred_at,
      request_fingerprint, conversation_id, outcome
    ) values (
      existing_event.id, source_app_id, source_credential_id, normalized_idempotency_key,
      normalized_external_type, normalized_external_id, request_occurred_at,
      normalized_fingerprint, existing_event.conversation_id, 'replayed'
    );
    result_status := 'replayed';
    result_event_id := existing_event.id;
    result_conversation_id := existing_event.conversation_id;
    result_created_at := existing_event.created_at;
    return next;
    return;
  end if;

  if exists (
    select 1
    from atum.conversation_provider_events event
    where event.app_id = source_app_id
      and event.external_ref_type = normalized_external_type
      and event.external_ref_id = normalized_external_id
  ) then
    result_status := 'external_reference_conflict';
    return next;
    return;
  end if;

  if not coalesce((
    select settings.enabled
    from atum.conversation_provider_settings settings
    where settings.singleton
  ), false) then
    result_status := 'conversation_unavailable';
    return next;
    return;
  end if;

  select * into target_policy
  from atum.conversation_provider_policies policy
  where policy.app_id = source_app_id
    and policy.policy_id = normalized_policy_id
    and policy.status = 'enabled';
  if not found then
    result_status := 'policy_not_allowed';
    return next;
    return;
  end if;

  if not atum.app_subject_relationship_is_authorized(source_app_id, low_user)
     or not atum.app_subject_relationship_is_authorized(source_app_id, high_user) then
    result_status := 'participant_not_authorized';
    return next;
    return;
  end if;

  perform pg_advisory_xact_lock(hashtextextended(low_user::text || ':' || high_user::text, 0));
  if not exists (select 1 from auth.users where id = low_user)
     or not exists (select 1 from auth.users where id = high_user)
     or exists (
       select 1
       from atum.blocks block
       where (block.blocker_user_id = low_user and block.blocked_user_id = high_user)
          or (block.blocker_user_id = high_user and block.blocked_user_id = low_user)
     ) then
    result_status := 'participant_unavailable';
    return next;
    return;
  end if;

  select * into rate_verdict
  from atum.check_rate_limit(
    'conversation-provider:' || source_app_id::text || ':' || normalized_policy_id,
    target_policy.rate_limit_count,
    target_policy.rate_limit_window_seconds
  );
  if not rate_verdict.allowed then
    result_status := 'rate_limited';
    result_retry_after_seconds := rate_verdict.retry_after_seconds;
    return next;
    return;
  end if;

  select * into target_profile
  from atum.anonymous_presentation_profiles profile
  where profile.id = target_policy.presentation_profile_id;
  if not found then
    result_status := 'conversation_unavailable';
    return next;
    return;
  end if;

  room_number := nextval('atum.anonymous_room_code_seq');
  room_code_value := atum.anonymous_room_code(room_number);
  alias_entry := target_profile.aliases -> (
    ((room_number - 1) % jsonb_array_length(target_profile.aliases))::integer
  );
  alias_key_value := alias_entry ->> 'key';
  alias_label_value := coalesce(
    alias_entry #>> array['labels', target_profile.default_locale],
    alias_entry #>> '{labels,en}',
    alias_key_value
  );
  avatar_key_value := target_profile.avatar_keys[
    ((room_number - 1) % cardinality(target_profile.avatar_keys))::integer + 1
  ];
  source_label_value := coalesce(
    target_profile.source_labels ->> target_profile.default_locale,
    target_profile.source_labels ->> 'en'
  );

  insert into atum.conversations (user_id, specialist, mode, kind, policy_id)
  values (null, null, 'anonymous', 'direct', normalized_policy_id)
  returning id into new_conversation_id;

  insert into atum.conversation_participants (
    conversation_id, participant_type, user_id, display_name
  ) values
    (new_conversation_id, 'user', low_user, null),
    (new_conversation_id, 'user', high_user, null);

  insert into atum.conversation_participant_settings (
    conversation_id, user_id, anon_key
  ) values
    (new_conversation_id, low_user, 'p1'),
    (new_conversation_id, high_user, 'p2');

  insert into atum.conversation_anonymous_presentations (
    conversation_id, app_id, policy_id, presentation_profile_id, locale,
    alias_key, alias_label, avatar_key, room_code, source_label
  ) values (
    new_conversation_id, source_app_id, normalized_policy_id,
    target_profile.id, target_profile.default_locale, alias_key_value,
    alias_label_value, avatar_key_value, room_code_value, source_label_value
  );

  insert into atum.conversation_provider_events (
    app_id, credential_id, idempotency_key, external_ref_type, external_ref_id,
    first_user_id, second_user_id, mode, policy_id, source_occurred_at,
    request_fingerprint, conversation_id
  ) values (
    source_app_id, source_credential_id, normalized_idempotency_key,
    normalized_external_type, normalized_external_id, low_user, high_user,
    'anonymous', normalized_policy_id, request_occurred_at,
    normalized_fingerprint, new_conversation_id
  ) returning id, created_at into new_event_id, new_event_created_at;

  insert into atum.conversation_provider_audits (
    event_id, source_app_id, credential_id, idempotency_key,
    external_ref_type, external_ref_id, source_occurred_at,
    request_fingerprint, conversation_id, outcome
  ) values (
    new_event_id, source_app_id, source_credential_id, normalized_idempotency_key,
    normalized_external_type, normalized_external_id, request_occurred_at,
    normalized_fingerprint, new_conversation_id, 'created'
  );

  result_status := 'created';
  result_event_id := new_event_id;
  result_conversation_id := new_conversation_id;
  result_created_at := new_event_created_at;
  return next;
end;
$$;

alter table atum.conversations alter column kind set not null;
alter table atum.conversations add constraint conversations_kind_shape check (
  (kind = 'specialist') = (specialist is not null)
  and (kind <> 'group' or (mode = 'normal' and specialist is null))
  and ((kind = 'group' and title is not null and title = btrim(title) and char_length(title) between 1 and 80)
    or (kind <> 'group' and title is null and retired_at is null))
);
revoke insert (kind, title, retired_at), update (kind, title, retired_at) on atum.conversations from anon, authenticated;
revoke insert (role, left_at, membership_epoch), update (role, left_at, membership_epoch)
  on atum.conversation_participants from anon, authenticated;

create function atum.enforce_group_participant_shape()
returns trigger language plpgsql security definer set search_path = '' as $$
declare room_kind atum.conversation_kind;
begin
  if tg_op = 'UPDATE' and exists(select 1 from atum.conversations c
      where c.id in (new.conversation_id,old.conversation_id) and c.kind = 'group')
      and (new.conversation_id, new.participant_type, new.user_id, new.specialist)
      is distinct from (old.conversation_id, old.participant_type, old.user_id, old.specialist) then
    raise exception 'membership_identity_immutable' using errcode = '42501';
  end if;
  select kind into room_kind from atum.conversations where id = new.conversation_id;
  if room_kind <> 'group' and (new.role <> 'member' or new.left_at is not null or new.membership_epoch <> 1) then
    raise exception 'invalid_non_group_membership' using errcode = '23514';
  end if;
  if room_kind = 'group' and new.participant_type <> 'user' then
    raise exception 'group_target_delivery_unavailable' using errcode = '55000';
  end if;
  if new.role = 'owner' and new.participant_type <> 'user' then
    raise exception 'group_owner_must_be_human' using errcode = '23514';
  end if;
  if tg_op = 'INSERT' then
    new.membership_epoch := 1;
  elsif new.left_at is distinct from old.left_at then
    new.membership_epoch := old.membership_epoch + 1;
  else
    new.membership_epoch := old.membership_epoch;
  end if;
  return new;
end; $$;
create trigger participants_enforce_group_shape before insert or update on atum.conversation_participants
  for each row execute function atum.enforce_group_participant_shape();

create function atum.enforce_group_owner()
returns trigger language plpgsql security definer set search_path = '' as $$
declare target_id uuid;
begin
  if tg_table_name = 'conversations' then target_id := coalesce(new.id, old.id);
  else target_id := coalesce(new.conversation_id, old.conversation_id); end if;
  if exists (select 1 from atum.conversations c where c.id = target_id and c.kind = 'group' and c.retired_at is null)
    and (select count(*) from atum.conversation_participants p where p.conversation_id = target_id
      and p.role = 'owner' and p.left_at is null and p.participant_type = 'user') <> 1 then
    raise exception 'group_requires_one_owner' using errcode = '23514';
  end if;
  return null;
end; $$;
create constraint trigger groups_require_owner after insert or update on atum.conversations
  deferrable initially deferred for each row execute function atum.enforce_group_owner();
create constraint trigger group_members_require_owner after insert or update or delete on atum.conversation_participants
  deferrable initially deferred for each row execute function atum.enforce_group_owner();

create function atum.group_assert_actor(actor_user_id uuid)
returns void language plpgsql security definer set search_path = '' as $$
begin
  -- Pin the auth row before room locks, including admission's FK checks.
  perform 1 from auth.users where id = actor_user_id for key share;
  if not found then raise exception 'forbidden' using errcode = '42501'; end if;
  if actor_user_id is null or not exists (select 1 from atum.handles h where h.user_id = actor_user_id)
    or exists (select 1 from atum_private.account_membership_runtime_settings s where s.singleton
      and s.data_access_enforced and not exists (select 1 from atum.account_memberships m
        where m.user_id = actor_user_id and m.status = 'active')) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
end; $$;

create function atum.group_operation_replay(actor_user_id uuid, client_operation_id uuid, operation_kind text, request_body jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare prior atum.desktop_messaging_operations%rowtype;
begin
  perform atum.group_assert_actor(actor_user_id);
  if client_operation_id is null then raise exception 'invalid_request' using errcode = '22023'; end if;
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(
    'atum.group-operation:' || actor_user_id::text || ':' || client_operation_id::text, 0));
  select * into prior from atum.desktop_messaging_operations o
    where o.actor_user_id = group_operation_replay.actor_user_id and o.operation_id = client_operation_id;
  if found then
    if prior.operation_kind <> group_operation_replay.operation_kind
      or prior.request_fingerprint <> encode(extensions.digest(request_body::text, 'sha256'), 'hex') then
      raise exception 'idempotency_conflict' using errcode = '23505';
    end if;
    return prior.result || jsonb_build_object('replayed', true);
  end if;
  return null;
end; $$;

create function atum.group_operation_commit(actor_user_id uuid, client_operation_id uuid, operation_kind text, request_body jsonb, operation_result jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  insert into atum.desktop_messaging_operations(actor_user_id, operation_id, operation_kind, request_fingerprint, result)
    values(actor_user_id, client_operation_id, operation_kind,
      encode(extensions.digest(request_body::text, 'sha256'), 'hex'), operation_result);
  return operation_result;
end; $$;

create function atum.group_assert_owner(actor_user_id uuid, target_conversation_id uuid)
returns void language plpgsql security definer set search_path = '' as $$
begin
  perform atum.lock_group_conversation(target_conversation_id);
  if not exists (select 1 from atum.conversations c join atum.conversation_participants p on p.conversation_id = c.id
    where c.id = target_conversation_id and c.kind = 'group' and p.user_id = actor_user_id
      and p.role = 'owner' and p.left_at is null) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if exists (select 1 from atum.conversations c where c.id = target_conversation_id and c.retired_at is not null) then
    raise exception 'group_retired' using errcode = '55000';
  end if;
end; $$;

create function atum.group_admit_human(actor_user_id uuid, target_conversation_id uuid, target_user_id uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare pair_key text;
begin
  perform atum.group_assert_actor(target_user_id);
  if target_user_id = actor_user_id or not exists (select 1 from atum.contacts c
    where c.owner_user_id = actor_user_id and c.contact_user_id = target_user_id) then
    raise exception 'group_contact_required' using errcode = '42501';
  end if;
  for pair_key in select distinct least(p.user_id::text, target_user_id::text) || ':' || greatest(p.user_id::text, target_user_id::text)
    from atum.conversation_participants p where p.conversation_id = target_conversation_id
      and p.participant_type = 'user' and p.left_at is null and p.user_id <> target_user_id order by 1
  loop
    perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(pair_key, 0));
  end loop;
  if exists (select 1 from atum.conversation_participants p where p.conversation_id = target_conversation_id
    and p.participant_type = 'user' and p.left_at is null and atum.is_blocked_between(p.user_id, target_user_id)) then
    raise exception 'group_admission_blocked' using errcode = '42501';
  end if;
  if not atum.is_active_conversation_member(target_user_id, target_conversation_id)
    and (select count(*) from atum.conversation_participants p where p.conversation_id = target_conversation_id
      and p.participant_type = 'user' and p.left_at is null) >= 32 then
    raise exception 'group_member_limit' using errcode = '22023';
  end if;
end; $$;

create function atum.group_record_event(target_conversation_id uuid, actor_user_id uuid, subject_user_id uuid, event_kind text)
returns uuid language plpgsql security definer set search_path = '' as $$
declare event_id uuid;
begin
  insert into atum.conversation_membership_events(conversation_id, actor_user_id, subject_user_id, kind, identity_snapshot)
    values(target_conversation_id, actor_user_id, subject_user_id, event_kind,
      coalesce((select jsonb_build_object('display_name', h.display_name, 'handle', h.handle)
        from atum.handles h where h.user_id = subject_user_id), '{}'::jsonb)) returning id into event_id;
  update atum.conversations set updated_at = clock_timestamp() where id = target_conversation_id;
  return event_id;
end; $$;

create function atum.create_group_conversation(actor_user_id uuid, requested_title text, member_user_ids uuid[], client_operation_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare request_body jsonb; replay jsonb; conversation_id uuid; member_id uuid; event_id uuid; members uuid[]; pair_key text;
begin
  if requested_title is null or char_length(btrim(requested_title)) not between 1 and 80
    or member_user_ids is null or cardinality(member_user_ids) not between 1 and 31
    or array_position(member_user_ids, null) is not null or actor_user_id = any(member_user_ids) then
    raise exception 'invalid_request' using errcode = '22023';
  end if;
  select array_agg(distinct member order by member) into members from unnest(member_user_ids) member;
  if cardinality(members) <> cardinality(member_user_ids) then raise exception 'invalid_request' using errcode = '22023'; end if;
  -- Acquire every human FK lock in one order before creating the room.
  for member_id in select u from unnest(members || actor_user_id) u order by u loop
    perform atum.group_assert_actor(member_id);
  end loop;
  request_body := jsonb_build_object('title', btrim(requested_title), 'members', members);
  replay := atum.group_operation_replay(actor_user_id, client_operation_id, 'create_group', request_body);
  if replay is not null then return replay; end if;
  if not coalesce((select creation_enabled from atum_private.group_runtime_settings where singleton), false) then
    raise exception 'group_creation_disabled' using errcode = '55000';
  end if;
  insert into atum.conversations(user_id, kind, title) values(actor_user_id, 'group', btrim(requested_title)) returning id into conversation_id;
  perform atum.lock_group_conversation(conversation_id);
  insert into atum.conversation_participants(conversation_id, participant_type, user_id, display_name, role)
    select conversation_id, 'user', actor_user_id, h.display_name, 'owner' from atum.handles h where h.user_id = actor_user_id;
  -- Prelock the whole admission set, not one member's pairs at a time.
  for pair_key in select a::text || ':' || b::text
    from unnest(members || actor_user_id) a cross join unnest(members || actor_user_id) b
    where a < b order by 1 loop
    perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(pair_key, 0));
  end loop;
  foreach member_id in array members loop
    perform atum.group_admit_human(actor_user_id, conversation_id, member_id);
    insert into atum.conversation_participants(conversation_id, participant_type, user_id, display_name)
      select conversation_id, 'user', member_id, h.display_name from atum.handles h where h.user_id = member_id;
  end loop;
  event_id := atum.group_record_event(conversation_id, actor_user_id, actor_user_id, 'created');
  return atum.group_operation_commit(actor_user_id, client_operation_id, 'create_group', request_body,
    jsonb_build_object('conversation_id', conversation_id, 'event_id', event_id, 'replayed', false));
end; $$;

-- A single guarded implementation shares idempotency and lifecycle validation
-- across the concrete service RPCs below. It is not exposed to HTTP clients.
create function atum.group_mutate(actor_user_id uuid, target_conversation_id uuid, target_user_id uuid, requested_title text, client_operation_id uuid, mutation_kind text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare request_body jsonb; replay jsonb; event_id uuid; subject_id uuid := target_user_id;
begin
  -- Account deletion locks auth rows before rooms. Match that order.
  perform 1 from auth.users where id in (actor_user_id, target_user_id) order by id for key share;
  request_body := jsonb_build_object('conversation_id', target_conversation_id, 'user_id', target_user_id, 'title', requested_title);
  replay := atum.group_operation_replay(actor_user_id, client_operation_id, mutation_kind, request_body);
  if replay is not null then return replay; end if;
  perform atum.lock_group_conversation(target_conversation_id);
  if mutation_kind = 'member_left' then
    subject_id := actor_user_id;
    if not exists (select 1 from atum.conversations c where c.id = target_conversation_id and c.kind = 'group')
      or not atum.is_active_conversation_member(actor_user_id, target_conversation_id) then
      raise exception 'forbidden' using errcode = '42501';
    end if;
  else
    perform atum.group_assert_owner(actor_user_id, target_conversation_id);
  end if;
  if mutation_kind = 'member_added' then
    perform atum.group_admit_human(actor_user_id, target_conversation_id, subject_id);
    if atum.is_active_conversation_member(subject_id, target_conversation_id) then
      return atum.group_operation_commit(actor_user_id, client_operation_id, mutation_kind, request_body,
        jsonb_build_object('conversation_id', target_conversation_id, 'replayed', false));
    end if;
    insert into atum.conversation_participants(conversation_id, participant_type, user_id, display_name)
      select target_conversation_id, 'user', subject_id, h.display_name from atum.handles h where h.user_id = subject_id
      on conflict (conversation_id, user_id) do update set left_at = null, role = 'member', display_name = excluded.display_name;
  elsif mutation_kind in ('member_removed', 'member_left') then
    if not atum.is_active_conversation_member(subject_id, target_conversation_id) then raise exception 'not_found' using errcode = 'P0001'; end if;
    if exists (select 1 from atum.conversation_participants p where p.conversation_id = target_conversation_id
      and p.user_id = subject_id and p.role = 'owner' and p.left_at is null)
      and exists (select 1 from atum.conversations c where c.id = target_conversation_id and c.retired_at is null) then
      raise exception 'group_owner_transfer_required' using errcode = '55000';
    end if;
    update atum.conversation_participants p set left_at = clock_timestamp()
      where p.conversation_id = target_conversation_id and p.user_id = subject_id and p.left_at is null;
  elsif mutation_kind = 'owner_transferred' then
    if subject_id = actor_user_id or not atum.is_active_conversation_member(subject_id, target_conversation_id) then
      raise exception 'invalid_request' using errcode = '22023';
    end if;
    update atum.conversation_participants p set role = 'member' where p.conversation_id = target_conversation_id and p.role = 'owner';
    update atum.conversation_participants p set role = 'owner' where p.conversation_id = target_conversation_id and p.user_id = subject_id;
  elsif mutation_kind = 'renamed' then
    if requested_title is null or char_length(btrim(requested_title)) not between 1 and 80 then raise exception 'invalid_request' using errcode = '22023'; end if;
    update atum.conversations set title = btrim(requested_title) where id = target_conversation_id;
  elsif mutation_kind = 'retired' then
    update atum.conversations set retired_at = clock_timestamp() where id = target_conversation_id;
  else raise exception 'invalid_request' using errcode = '22023';
  end if;
  event_id := atum.group_record_event(target_conversation_id, actor_user_id, subject_id, mutation_kind);
  return atum.group_operation_commit(actor_user_id, client_operation_id, mutation_kind, request_body,
    jsonb_build_object('conversation_id', target_conversation_id, 'event_id', event_id, 'replayed', false));
end; $$;

create function atum.add_group_participant(actor_user_id uuid, target_conversation_id uuid, target_user_id uuid, client_operation_id uuid)
returns jsonb language sql security definer set search_path = '' as $$ select atum.group_mutate(actor_user_id, target_conversation_id, target_user_id, null, client_operation_id, 'member_added'); $$;
create function atum.remove_group_participant(actor_user_id uuid, target_conversation_id uuid, target_user_id uuid, client_operation_id uuid)
returns jsonb language sql security definer set search_path = '' as $$ select atum.group_mutate(actor_user_id, target_conversation_id, target_user_id, null, client_operation_id, 'member_removed'); $$;
create function atum.leave_group_conversation(actor_user_id uuid, target_conversation_id uuid, client_operation_id uuid)
returns jsonb language sql security definer set search_path = '' as $$ select atum.group_mutate(actor_user_id, target_conversation_id, actor_user_id, null, client_operation_id, 'member_left'); $$;
create function atum.rename_group_conversation(actor_user_id uuid, target_conversation_id uuid, requested_title text, client_operation_id uuid)
returns jsonb language sql security definer set search_path = '' as $$ select atum.group_mutate(actor_user_id, target_conversation_id, null, requested_title, client_operation_id, 'renamed'); $$;
create function atum.transfer_group_owner(actor_user_id uuid, target_conversation_id uuid, target_user_id uuid, client_operation_id uuid)
returns jsonb language sql security definer set search_path = '' as $$ select atum.group_mutate(actor_user_id, target_conversation_id, target_user_id, null, client_operation_id, 'owner_transferred'); $$;
create function atum.retire_group_conversation(actor_user_id uuid, target_conversation_id uuid, client_operation_id uuid)
returns jsonb language sql security definer set search_path = '' as $$ select atum.group_mutate(actor_user_id, target_conversation_id, null, null, client_operation_id, 'retired'); $$;

create function atum.group_account_deletion()
returns trigger language plpgsql security definer set search_path = '' as $$
declare room_id uuid; successor uuid;
begin
  for room_id in select c.id from atum.conversations c join atum.conversation_participants p on p.conversation_id = c.id
    where c.kind = 'group' and p.user_id = old.id and p.left_at is null order by c.id
  loop
    perform atum.lock_group_conversation(room_id);
    if exists (select 1 from atum.conversation_participants p join atum.conversations c on c.id = p.conversation_id
      where p.conversation_id = room_id and p.user_id = old.id and p.role = 'owner' and p.left_at is null and c.retired_at is null) then
      select p.user_id into successor from atum.conversation_participants p where p.conversation_id = room_id
        and p.participant_type = 'user' and p.left_at is null and p.user_id <> old.id order by p.created_at, p.id limit 1;
      if successor is null then
        update atum.conversations set retired_at = clock_timestamp() where id = room_id;
        perform atum.group_record_event(room_id, old.id, old.id, 'retired');
      else
        update atum.conversation_participants p set role = 'member' where p.conversation_id = room_id and p.user_id = old.id;
        update atum.conversation_participants p set role = 'owner' where p.conversation_id = room_id and p.user_id = successor;
        perform atum.group_record_event(room_id, old.id, successor, 'owner_transferred');
      end if;
    end if;
    update atum.conversation_participants p set left_at = clock_timestamp() where p.conversation_id = room_id and p.user_id = old.id and p.left_at is null;
    perform atum.group_record_event(room_id, old.id, old.id, 'account_deleted');
  end loop;
  return old;
end; $$;
create trigger auth_user_group_departure before delete on auth.users
  for each row execute function atum.group_account_deletion();

-- No explicit-actor helper is client-callable. RLS uses the auth-bound wrappers
-- replaced in 0087. Grant only the seven intended service mutation entry points.
do $$ declare fn record; begin
  for fn in select p.oid::regprocedure as signature from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'atum' and (p.proname like 'group\_%' escape '\' or p.proname in (
      'is_active_conversation_member','lock_group_conversation','enforce_conversation_kind','enforce_group_participant_shape','enforce_group_owner',
      'create_group_conversation','add_group_participant','remove_group_participant','leave_group_conversation',
      'rename_group_conversation','transfer_group_owner','retire_group_conversation'))
  loop execute format('revoke all on function %s from public, anon, authenticated, service_role', fn.signature); end loop;
end; $$;
grant execute on function atum.create_group_conversation(uuid,text,uuid[],uuid),
  atum.add_group_participant(uuid,uuid,uuid,uuid), atum.remove_group_participant(uuid,uuid,uuid,uuid),
  atum.leave_group_conversation(uuid,uuid,uuid), atum.rename_group_conversation(uuid,uuid,text,uuid),
  atum.transfer_group_owner(uuid,uuid,uuid,uuid), atum.retire_group_conversation(uuid,uuid,uuid)
  to service_role;
