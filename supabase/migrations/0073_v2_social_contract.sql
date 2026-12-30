-- Atum social contract v1. This adapts the shipped handles, directional
-- contacts, blocks, and deterministic direct-conversation authority. It does
-- not create a second relationship or message-delivery model.

alter table atum.handles
  add column social_profile_id uuid not null default gen_random_uuid();

alter table atum.handles
  add constraint handles_social_profile_id_key unique (social_profile_id);

comment on column atum.handles.social_profile_id is
  'Opaque public social identifier. Auth subject UUIDs never cross the social v1 API.';

create table atum.social_pair_versions (
  left_user_id uuid not null references auth.users (id) on delete cascade,
  right_user_id uuid not null references auth.users (id) on delete cascade,
  version bigint not null default 0 check (version >= 0),
  updated_at timestamptz not null default now(),
  primary key (left_user_id, right_user_id),
  check (left_user_id < right_user_id)
);

create table atum.social_change_ledger (
  change_id bigint generated always as identity primary key,
  user_id uuid not null references auth.users (id) on delete cascade,
  account_epoch uuid not null references atum.account_memberships (id) on delete cascade,
  peer_profile_id uuid not null,
  pair_version bigint not null check (pair_version >= 1),
  projection jsonb not null,
  occurred_at timestamptz not null default now(),
  unique (user_id, peer_profile_id, pair_version)
);

create index social_change_ledger_user_change_idx
  on atum.social_change_ledger (user_id, change_id);

create table atum.social_operations (
  actor_user_id uuid not null references auth.users (id) on delete cascade,
  account_epoch uuid not null references atum.account_memberships (id) on delete cascade,
  operation_id uuid not null,
  operation_kind text not null
    check (operation_kind in ('request', 'accept', 'decline', 'block', 'unblock')),
  target_profile_id uuid not null,
  request_fingerprint text not null check (request_fingerprint ~ '^[0-9a-f]{64}$'),
  result jsonb not null,
  created_at timestamptz not null default now(),
  primary key (actor_user_id, operation_id)
);

alter table atum.social_pair_versions enable row level security;
alter table atum.social_change_ledger enable row level security;
alter table atum.social_operations enable row level security;

revoke all on atum.social_pair_versions from public, anon, authenticated, service_role;
revoke all on atum.social_change_ledger from public, anon, authenticated, service_role;
revoke all on atum.social_operations from public, anon, authenticated, service_role;
grant all on atum.social_pair_versions to service_role;
grant all on atum.social_change_ledger to service_role;
grant all on atum.social_operations to service_role;
grant usage, select on sequence atum.social_change_ledger_change_id_seq to service_role;

create function atum.social_account_epoch(actor_user_id uuid)
returns uuid
language sql
stable
security definer
set search_path = ''
as $$
  select membership.id
  from atum.account_memberships membership
  where membership.user_id = actor_user_id
    and membership.status = 'active';
$$;

create function atum.social_direct_thread_id(left_user_id uuid, right_user_id uuid)
returns uuid
language sql
stable
security definer
set search_path = ''
as $$
  select mine.conversation_id
  from atum.conversation_participants mine
  join atum.conversation_participants peer
    on peer.conversation_id = mine.conversation_id
   and peer.participant_type = 'user'
   and peer.user_id = right_user_id
  join atum.conversations conversation on conversation.id = mine.conversation_id
  where mine.participant_type = 'user'
    and mine.user_id = left_user_id
    and conversation.mode = 'normal'
    and not exists (
      select 1
      from atum.conversation_participants extra
      where extra.conversation_id = mine.conversation_id
        and extra.id not in (mine.id, peer.id)
    )
  order by mine.conversation_id
  limit 1;
$$;

create function atum.social_projection(actor_user_id uuid, peer_user_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  profile atum.handles%rowtype;
  pair_version bigint;
  actor_blocked boolean;
  peer_blocked boolean;
  actor_contact boolean;
  peer_contact boolean;
  state text;
  thread_id uuid;
begin
  select * into profile from atum.handles where user_id = peer_user_id;
  select version into pair_version
  from atum.social_pair_versions
  where left_user_id = least(actor_user_id, peer_user_id)
    and right_user_id = greatest(actor_user_id, peer_user_id);

  actor_blocked := exists (
    select 1 from atum.blocks
    where blocker_user_id = actor_user_id and blocked_user_id = peer_user_id
  );
  peer_blocked := exists (
    select 1 from atum.blocks
    where blocker_user_id = peer_user_id and blocked_user_id = actor_user_id
  );

  if profile.user_id is null
     or atum.social_account_epoch(peer_user_id) is null
     or peer_blocked then
    return jsonb_build_object(
      'availability', 'unavailable',
      'profile', null,
      'state', 'unavailable',
      'version', 0,
      'can_message', false,
      'direct_thread_id', null
    );
  end if;

  if actor_blocked then
    state := 'blocked_by_me';
  else
    actor_contact := exists (
      select 1 from atum.contacts
      where owner_user_id = actor_user_id and contact_user_id = peer_user_id
    );
    peer_contact := exists (
      select 1 from atum.contacts
      where owner_user_id = peer_user_id and contact_user_id = actor_user_id
    );
    state := case
      when actor_contact and peer_contact then 'connected'
      when actor_contact then 'outgoing_pending'
      when peer_contact then 'incoming_pending'
      else 'none'
    end;
  end if;

  thread_id := atum.social_direct_thread_id(actor_user_id, peer_user_id);
  return jsonb_build_object(
    'availability', 'available',
    'profile', jsonb_build_object(
      'profile_id', profile.social_profile_id,
      'display_name', profile.display_name,
      'handle', profile.handle,
      'verified', false,
      'avatar', null
    ),
    'state', state,
    'version', coalesce(pair_version, 0),
    'can_message', state = 'connected' and thread_id is not null,
    'direct_thread_id', thread_id
  );
end;
$$;

create function atum.emit_social_pair_change(first_user_id uuid, second_user_id uuid)
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
  left_id uuid := least(first_user_id, second_user_id);
  right_id uuid := greatest(first_user_id, second_user_id);
  next_version bigint;
  first_epoch uuid;
  second_epoch uuid;
  first_profile uuid;
  second_profile uuid;
begin
  if first_user_id is null or second_user_id is null or first_user_id = second_user_id then
    return null;
  end if;
  -- Account deletion may cascade through contacts after the Auth parent row is
  -- already gone. Derived social state must disappear with that authority, not
  -- attempt to recreate a pair-version row that references the deleted user.
  if not exists (select 1 from auth.users where id = first_user_id)
     or not exists (select 1 from auth.users where id = second_user_id) then
    return null;
  end if;
  insert into atum.social_pair_versions (left_user_id, right_user_id, version)
  values (left_id, right_id, 1)
  on conflict (left_user_id, right_user_id) do update
    set version = atum.social_pair_versions.version + 1,
        updated_at = clock_timestamp()
  returning version into next_version;

  first_epoch := atum.social_account_epoch(first_user_id);
  second_epoch := atum.social_account_epoch(second_user_id);
  select social_profile_id into first_profile from atum.handles where user_id = first_user_id;
  select social_profile_id into second_profile from atum.handles where user_id = second_user_id;

  if first_epoch is not null and second_profile is not null then
    insert into atum.social_change_ledger (
      user_id, account_epoch, peer_profile_id, pair_version, projection
    ) values (
      first_user_id, first_epoch, second_profile, next_version,
      atum.social_projection(first_user_id, second_user_id)
    );
  end if;
  if second_epoch is not null and first_profile is not null then
    insert into atum.social_change_ledger (
      user_id, account_epoch, peer_profile_id, pair_version, projection
    ) values (
      second_user_id, second_epoch, first_profile, next_version,
      atum.social_projection(second_user_id, first_user_id)
    );
  end if;
  return next_version;
end;
$$;

create function atum.capture_social_contact_change()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if current_setting('atum.social.suppress_capture', true) = 'true' then
    return coalesce(new, old);
  end if;
  perform atum.emit_social_pair_change(
    coalesce(new.owner_user_id, old.owner_user_id),
    coalesce(new.contact_user_id, old.contact_user_id)
  );
  return coalesce(new, old);
end;
$$;

create function atum.capture_social_block_change()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if current_setting('atum.social.suppress_capture', true) = 'true' then
    return coalesce(new, old);
  end if;
  if tg_op = 'INSERT' then
    -- Reconcile the shipped safety/report RPCs with social v1: every block
    -- ends pending/connected contact rows, and unblock never recreates them.
    delete from atum.contacts
    where (owner_user_id = new.blocker_user_id and contact_user_id = new.blocked_user_id)
       or (owner_user_id = new.blocked_user_id and contact_user_id = new.blocker_user_id);
  end if;
  perform atum.emit_social_pair_change(
    coalesce(new.blocker_user_id, old.blocker_user_id),
    coalesce(new.blocked_user_id, old.blocked_user_id)
  );
  return coalesce(new, old);
end;
$$;

create trigger contacts_capture_social_change
  after insert or delete on atum.contacts
  for each row execute function atum.capture_social_contact_change();

create trigger blocks_capture_social_change
  after insert or delete on atum.blocks
  for each row execute function atum.capture_social_block_change();

create function atum.social_lookup(actor_user_id uuid, query text)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  peer_id uuid;
  actor_epoch uuid;
begin
  actor_epoch := atum.social_account_epoch(actor_user_id);
  if actor_epoch is null then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if query is null or char_length(trim(query)) < 3 or char_length(query) > 80 then
    raise exception 'invalid_request' using errcode = '22023';
  end if;
  select user_id into peer_id
  from atum.handles
  where handle = lower(trim(leading '@' from trim(query)))
    and user_id <> actor_user_id;
  if peer_id is null then
    return jsonb_build_object(
      'account_epoch', actor_epoch,
      'projection', jsonb_build_object(
        'availability', 'unavailable', 'profile', null, 'state', 'unavailable',
        'version', 0, 'can_message', false, 'direct_thread_id', null
      )
    );
  end if;
  return jsonb_build_object(
    'account_epoch', actor_epoch,
    'projection', atum.social_projection(actor_user_id, peer_id)
  );
end;
$$;

create function atum.social_mutate(
  actor_user_id uuid,
  expected_account_epoch uuid,
  target_profile_id uuid,
  requested_action text,
  requested_operation_id uuid,
  normalized_request_fingerprint text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  actual_epoch uuid;
  peer_id uuid;
  existing atum.social_operations%rowtype;
  result jsonb;
begin
  actual_epoch := atum.social_account_epoch(actor_user_id);
  if actual_epoch is null or actual_epoch is distinct from expected_account_epoch then
    raise exception 'account_epoch_mismatch' using errcode = '42501';
  end if;
  if requested_action not in ('request', 'accept', 'decline', 'block', 'unblock')
     or requested_operation_id is null
     or normalized_request_fingerprint !~ '^[0-9a-f]{64}$' then
    raise exception 'invalid_request' using errcode = '22023';
  end if;

  perform pg_advisory_xact_lock(hashtextextended(
    'atum.social-operation:' || actor_user_id::text || ':' || requested_operation_id::text, 0
  ));
  select * into existing
  from atum.social_operations operation
  where operation.actor_user_id = social_mutate.actor_user_id
    and operation.operation_id = requested_operation_id;
  if existing.operation_id is not null then
    if existing.account_epoch is distinct from expected_account_epoch
       or existing.operation_kind <> requested_action
       or existing.target_profile_id <> target_profile_id
       or existing.request_fingerprint <> normalized_request_fingerprint then
      raise exception 'idempotency_conflict' using errcode = '23505';
    end if;
    return existing.result || jsonb_build_object('replayed', true);
  end if;

  select user_id into peer_id
  from atum.handles
  where social_profile_id = target_profile_id and user_id <> actor_user_id;
  if peer_id is null or atum.social_account_epoch(peer_id) is null then
    result := jsonb_build_object(
      'account_epoch', actual_epoch, 'operation_id', requested_operation_id,
      'replayed', false, 'projection', jsonb_build_object(
        'availability', 'unavailable', 'profile', null, 'state', 'unavailable',
        'version', 0, 'can_message', false, 'direct_thread_id', null
      )
    );
  else
    perform pg_advisory_xact_lock(hashtextextended(
      least(actor_user_id::text, peer_id::text) || ':' ||
      greatest(actor_user_id::text, peer_id::text), 0
    ));
    perform set_config('atum.social.suppress_capture', 'true', true);

    if requested_action = 'request' then
      if not atum.is_blocked_between(actor_user_id, peer_id)
         and not exists (
           select 1 from atum.contacts
           where owner_user_id = peer_id and contact_user_id = actor_user_id
         ) then
        insert into atum.contacts (owner_user_id, contact_user_id)
        values (actor_user_id, peer_id)
        on conflict (owner_user_id, contact_user_id) do nothing;
      end if;
    elsif requested_action = 'accept' then
      if not atum.is_blocked_between(actor_user_id, peer_id)
         and exists (
           select 1 from atum.contacts
           where owner_user_id = peer_id and contact_user_id = actor_user_id
         ) then
        insert into atum.contacts (owner_user_id, contact_user_id)
        values (actor_user_id, peer_id)
        on conflict (owner_user_id, contact_user_id) do nothing;
        perform atum.ensure_direct_conversation(actor_user_id, peer_id);
      end if;
    elsif requested_action = 'decline' then
      delete from atum.contacts
      where owner_user_id = peer_id and contact_user_id = actor_user_id;
    elsif requested_action = 'block' then
      insert into atum.blocks (blocker_user_id, blocked_user_id)
      values (actor_user_id, peer_id)
      on conflict (blocker_user_id, blocked_user_id) do nothing;
      delete from atum.contacts
      where (owner_user_id = actor_user_id and contact_user_id = peer_id)
         or (owner_user_id = peer_id and contact_user_id = actor_user_id);
    elsif requested_action = 'unblock' then
      delete from atum.blocks
      where blocker_user_id = actor_user_id and blocked_user_id = peer_id;
    end if;

    perform set_config('atum.social.suppress_capture', 'false', true);
    perform atum.emit_social_pair_change(actor_user_id, peer_id);

    result := jsonb_build_object(
      'account_epoch', actual_epoch,
      'operation_id', requested_operation_id,
      'replayed', false,
      'projection', atum.social_projection(actor_user_id, peer_id)
    );
  end if;

  insert into atum.social_operations (
    actor_user_id, account_epoch, operation_id, operation_kind,
    target_profile_id, request_fingerprint, result
  ) values (
    actor_user_id, actual_epoch, requested_operation_id, requested_action,
    target_profile_id, normalized_request_fingerprint, result
  );
  return result;
end;
$$;

create function atum.social_sync(
  actor_user_id uuid,
  expected_account_epoch uuid,
  after_change_id bigint default 0,
  requested_limit integer default 100
)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  actual_epoch uuid;
  changes jsonb;
  next_change bigint;
begin
  actual_epoch := atum.social_account_epoch(actor_user_id);
  if actual_epoch is null or actual_epoch is distinct from expected_account_epoch then
    raise exception 'account_epoch_mismatch' using errcode = '42501';
  end if;
  if after_change_id < 0 or requested_limit < 1 or requested_limit > 100 then
    raise exception 'invalid_request' using errcode = '22023';
  end if;
  select coalesce(jsonb_agg(jsonb_build_object(
      'change_id', selected.change_id::text,
      'projection', selected.projection
    ) order by selected.change_id), '[]'::jsonb),
    coalesce(max(selected.change_id), after_change_id)
  into changes, next_change
  from (
    select change_id, projection
    from atum.social_change_ledger ledger
    where ledger.user_id = actor_user_id
      and ledger.account_epoch = actual_epoch
      and ledger.change_id > after_change_id
    order by ledger.change_id
    limit requested_limit
  ) selected;
  return jsonb_build_object(
    'account_epoch', actual_epoch,
    'changes', changes,
    'next_cursor', next_change::text,
    'has_more', exists (
      select 1 from atum.social_change_ledger ledger
      where ledger.user_id = actor_user_id
        and ledger.account_epoch = actual_epoch
        and ledger.change_id > next_change
    )
  );
end;
$$;

-- Backfill one current projection per existing social pair. Pair rows are
-- derived from the shipped contact/block authorities; no relationship rows are
-- duplicated.
do $$
declare
  pair record;
begin
  for pair in
    select distinct least(owner_user_id, contact_user_id) as left_id,
      greatest(owner_user_id, contact_user_id) as right_id
    from atum.contacts
    union
    select distinct least(blocker_user_id, blocked_user_id),
      greatest(blocker_user_id, blocked_user_id)
    from atum.blocks
  loop
    perform atum.emit_social_pair_change(pair.left_id, pair.right_id);
  end loop;
end;
$$;

revoke all on function atum.social_account_epoch(uuid) from public, anon, authenticated;
revoke all on function atum.social_direct_thread_id(uuid, uuid) from public, anon, authenticated;
revoke all on function atum.social_projection(uuid, uuid) from public, anon, authenticated;
revoke all on function atum.emit_social_pair_change(uuid, uuid) from public, anon, authenticated;
revoke all on function atum.capture_social_contact_change() from public, anon, authenticated;
revoke all on function atum.capture_social_block_change() from public, anon, authenticated;
revoke all on function atum.social_lookup(uuid, text) from public, anon, authenticated;
revoke all on function atum.social_mutate(uuid, uuid, uuid, text, uuid, text) from public, anon, authenticated;
revoke all on function atum.social_sync(uuid, uuid, bigint, integer) from public, anon, authenticated;
grant execute on function atum.social_account_epoch(uuid) to service_role;
grant execute on function atum.social_direct_thread_id(uuid, uuid) to service_role;
grant execute on function atum.social_projection(uuid, uuid) to service_role;
grant execute on function atum.emit_social_pair_change(uuid, uuid) to service_role;
grant execute on function atum.social_lookup(uuid, text) to service_role;
grant execute on function atum.social_mutate(uuid, uuid, uuid, text, uuid, text) to service_role;
grant execute on function atum.social_sync(uuid, uuid, bigint, integer) to service_role;
