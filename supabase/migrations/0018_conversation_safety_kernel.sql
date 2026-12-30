-- Messaging safety kernel and the fail-closed anonymous-conversation seam.
--
-- Anonymous rooms deliberately share Atum's canonical conversation tables,
-- but authenticated clients cannot read their raw rows. A later provider
-- checkpoint must supply the one allowlisted serializer and sanitized
-- Realtime broadcast path before any application route may create such a room.

create type atum.conversation_mode as enum ('normal', 'anonymous');
create type atum.report_reason as enum ('harassment', 'spam', 'unsafe', 'other');
create type atum.report_status as enum ('open', 'reviewed', 'closed');

alter table atum.conversations
  add column mode atum.conversation_mode not null default 'normal',
  add column policy_id text,
  add constraint conversations_mode_policy_check check (
    (mode = 'normal' and policy_id is null)
    or (
      mode = 'anonymous'
      and user_id is null
      and specialist is null
      and policy_id ~ '^[a-z][a-z0-9-]*(\.[a-z][a-z0-9-]*)*\.v[1-9][0-9]*$'
    )
  );

create index conversations_mode_updated_idx
  on atum.conversations (mode, updated_at desc);

-- A browser-generated message key is scoped to one conversation. This avoids
-- unrelated normal/anonymous threads conflicting when a client key is reused.
drop index if exists atum.messages_client_idempotency_unique;
create unique index messages_client_idempotency_unique
  on atum.messages (conversation_id, sender_id, (metadata ->> 'client_message_id'))
  where sender_type = 'user' and metadata ? 'client_message_id';

alter table atum.conversation_participants
  add constraint conversation_participants_conversation_user_unique
  unique (conversation_id, user_id);

-- Mute/clear state and anonymous pseudonyms are participant-private. Keeping
-- them out of the Realtime-published participant row preserves normal chat's
-- table-level SELECT/CDC contract without exposing these fields to the peer.
create table atum.conversation_participant_settings (
  conversation_id uuid not null,
  user_id uuid not null,
  muted_at timestamptz,
  cleared_at timestamptz,
  anon_key text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  primary key (conversation_id, user_id),
  foreign key (conversation_id, user_id)
    references atum.conversation_participants (conversation_id, user_id)
    on delete cascade,
  check (anon_key is null or anon_key ~ '^p[1-9][0-9]{0,2}$')
);

create unique index conversation_participant_settings_anon_key_unique
  on atum.conversation_participant_settings (conversation_id, anon_key)
  where anon_key is not null;

create trigger conversation_participant_settings_set_updated_at
  before update on atum.conversation_participant_settings
  for each row execute function atum.set_updated_at();

alter table atum.conversation_participant_settings enable row level security;
revoke all on atum.conversation_participant_settings from public, anon, authenticated;
grant select, insert, update, delete on atum.conversation_participant_settings to service_role;

create table atum.blocks (
  blocker_user_id uuid not null references auth.users (id) on delete cascade,
  blocked_user_id uuid not null references auth.users (id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (blocker_user_id, blocked_user_id),
  check (blocker_user_id <> blocked_user_id)
);

create index blocks_blocked_user_id_idx on atum.blocks (blocked_user_id);

alter table atum.blocks enable row level security;
revoke all on atum.blocks from public, anon, authenticated;
grant select, insert, delete on atum.blocks to service_role;

-- A block row contains both identities. It is therefore service-only even for
-- the blocker: exposing "my blocks" would deanonymize a peer after blocking.

create table atum.reports (
  id uuid primary key default gen_random_uuid(),
  client_report_id uuid not null,
  reporter_user_id uuid references auth.users (id) on delete set null,
  reported_user_id uuid references auth.users (id) on delete set null,
  conversation_id uuid references atum.conversations (id) on delete set null,
  message_id uuid references atum.messages (id) on delete set null,
  reason atum.report_reason not null,
  note text,
  auto_blocked boolean not null,
  status atum.report_status not null default 'open',
  created_at timestamptz not null default now(),
  reviewed_at timestamptz,
  unique (reporter_user_id, client_report_id),
  check (reporter_user_id is null or reported_user_id is null or reporter_user_id <> reported_user_id),
  check (note is null or char_length(note) <= 2000),
  check ((status = 'open') = (reviewed_at is null))
);

create index reports_status_created_idx on atum.reports (status, created_at);
create index reports_conversation_id_idx on atum.reports (conversation_id)
  where conversation_id is not null;

alter table atum.reports enable row level security;
revoke all on atum.reports from public, anon, authenticated;
grant select, insert on atum.reports to service_role;
grant update (status, reviewed_at) on atum.reports to service_role;

create function atum.enforce_report_evidence_immutability()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.id is distinct from old.id
    or new.client_report_id is distinct from old.client_report_id
    or new.reason is distinct from old.reason
    or new.note is distinct from old.note
    or new.auto_blocked is distinct from old.auto_blocked
    or new.created_at is distinct from old.created_at
  then
    raise exception 'report evidence is immutable' using errcode = '22023';
  end if;

  -- FK-owned account/content deletion may null a reference, but no reference
  -- can be replaced, restored, or changed to a different identity.
  if (new.reporter_user_id is distinct from old.reporter_user_id
      and not (old.reporter_user_id is not null and new.reporter_user_id is null))
    or (new.reported_user_id is distinct from old.reported_user_id
      and not (old.reported_user_id is not null and new.reported_user_id is null))
    or (new.conversation_id is distinct from old.conversation_id
      and not (old.conversation_id is not null and new.conversation_id is null))
    or (new.message_id is distinct from old.message_id
      and not (old.message_id is not null and new.message_id is null))
  then
    raise exception 'report evidence references are immutable' using errcode = '22023';
  end if;
  return new;
end;
$$;

revoke all on function atum.enforce_report_evidence_immutability() from public, anon, authenticated;

create trigger reports_enforce_evidence_immutability
  before update on atum.reports
  for each row execute function atum.enforce_report_evidence_immutability();

create function atum.enforce_conversation_mode_immutability()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.mode is distinct from old.mode or new.policy_id is distinct from old.policy_id then
    raise exception 'conversation mode and policy are immutable' using errcode = '22023';
  end if;
  return new;
end;
$$;

revoke all on function atum.enforce_conversation_mode_immutability() from public, anon, authenticated;

create trigger conversations_enforce_mode_immutability
  before update of mode, policy_id on atum.conversations
  for each row execute function atum.enforce_conversation_mode_immutability();

-- Anonymous participant rows retain only the internal Atum UUID. Identity
-- labels are produced by the server serializer, never copied into this row.
create function atum.enforce_participant_mode_shape()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  target_mode atum.conversation_mode;
begin
  select conversation.mode into target_mode
  from atum.conversations conversation
  where conversation.id = new.conversation_id;

  if target_mode is null then
    raise exception 'conversation not found' using errcode = '23503';
  end if;

  if target_mode = 'anonymous' then
    if new.participant_type <> 'user'
      or new.user_id is null
      or new.specialist is not null
      or new.display_name is not null
    then
      raise exception 'invalid anonymous participant' using errcode = '22023';
    end if;
  end if;

  return new;
end;
$$;

revoke all on function atum.enforce_participant_mode_shape() from public, anon, authenticated;

create trigger conversation_participants_enforce_mode_shape
  before insert or update of conversation_id, participant_type, user_id, specialist, display_name
  on atum.conversation_participants
  for each row execute function atum.enforce_participant_mode_shape();

create function atum.enforce_participant_settings_mode_shape()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  target_mode atum.conversation_mode;
begin
  select conversation.mode into target_mode
  from atum.conversations conversation
  where conversation.id = new.conversation_id;

  if target_mode = 'anonymous' and new.anon_key is null then
    raise exception 'anonymous participant requires a pseudonym' using errcode = '22023';
  elsif target_mode = 'normal' and new.anon_key is not null then
    raise exception 'normal participant cannot have anonymous key' using errcode = '22023';
  elsif target_mode is null then
    raise exception 'conversation not found' using errcode = '23503';
  end if;
  return new;
end;
$$;

revoke all on function atum.enforce_participant_settings_mode_shape() from public, anon, authenticated;

create trigger conversation_participant_settings_enforce_mode_shape
  before insert or update of conversation_id, user_id, anon_key
  on atum.conversation_participant_settings
  for each row execute function atum.enforce_participant_settings_mode_shape();

create function atum.is_blocked_between(left_user_id uuid, right_user_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from atum.blocks block
    where (block.blocker_user_id = left_user_id and block.blocked_user_id = right_user_id)
       or (block.blocker_user_id = right_user_id and block.blocked_user_id = left_user_id)
  );
$$;

-- Do not grant this pairwise identity oracle to a browser role. It is called
-- only from owner/service functions below.
revoke all on function atum.is_blocked_between(uuid, uuid) from public, anon, authenticated;
grant execute on function atum.is_blocked_between(uuid, uuid) to service_role;

create function atum.conversation_has_block(target_conversation_id uuid, actor_user_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from atum.conversation_participants participant
    join atum.blocks block on
      (block.blocker_user_id = actor_user_id and block.blocked_user_id = participant.user_id)
      or (block.blocker_user_id = participant.user_id and block.blocked_user_id = actor_user_id)
    where participant.conversation_id = target_conversation_id
      and participant.participant_type = 'user'
      and participant.user_id <> actor_user_id
  );
$$;

revoke all on function atum.conversation_has_block(uuid, uuid) from public, anon, authenticated;
grant execute on function atum.conversation_has_block(uuid, uuid) to service_role;

-- This browser-callable helper takes only a conversation ID and binds the user
-- from auth.uid(), avoiding a pairwise block/identity oracle.
create function atum.can_use_conversation_live(target_conversation_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from atum.conversations conversation
    join atum.conversation_participants mine
      on mine.conversation_id = conversation.id
      and mine.user_id = (select auth.uid())
    where conversation.id = target_conversation_id
      and conversation.mode = 'normal'
      and not exists (
        select 1
        from atum.conversation_participants peer
        join atum.blocks block on
          (block.blocker_user_id = mine.user_id and block.blocked_user_id = peer.user_id)
          or (block.blocker_user_id = peer.user_id and block.blocked_user_id = mine.user_id)
        where peer.conversation_id = conversation.id
          and peer.participant_type = 'user'
          and peer.user_id <> mine.user_id
      )
  );
$$;

revoke all on function atum.can_use_conversation_live(uuid) from public, anon;
grant execute on function atum.can_use_conversation_live(uuid) to authenticated;

create function atum.can_read_raw_conversation(target_conversation_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from atum.conversations conversation
    join atum.conversation_participants participant
      on participant.conversation_id = conversation.id
      and participant.user_id = (select auth.uid())
    where conversation.id = target_conversation_id
      and conversation.mode = 'normal'
  );
$$;

revoke all on function atum.can_read_raw_conversation(uuid) from public, anon;
grant execute on function atum.can_read_raw_conversation(uuid) to authenticated;

create function atum.can_read_raw_message(
  target_conversation_id uuid,
  message_created_at timestamptz
)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from atum.conversations conversation
    join atum.conversation_participants participant
      on participant.conversation_id = conversation.id
      and participant.user_id = (select auth.uid())
    left join atum.conversation_participant_settings settings
      on settings.conversation_id = participant.conversation_id
      and settings.user_id = participant.user_id
    where conversation.id = target_conversation_id
      and conversation.mode = 'normal'
      and (settings.cleared_at is null or message_created_at > settings.cleared_at)
  );
$$;

revoke all on function atum.can_read_raw_message(uuid, timestamptz) from public, anon;
grant execute on function atum.can_read_raw_message(uuid, timestamptz) to authenticated;

-- Raw authenticated reads remain available for normal chat, including the
-- current postgres_changes path. Anonymous rows are invisible: RLS cannot
-- redact sender_id or reaction.user_id, so those rows require the later API
-- projection and sanitized broadcast path. Preserve the original owner
-- fallback for legacy normal rows whose participant record is absent.
drop policy if exists "users select own conversations" on atum.conversations;
create policy "users select own normal conversations"
  on atum.conversations for select
  using (
    mode = 'normal'
    and (
      (select auth.uid()) = user_id
      or atum.is_conversation_participant(id)
    )
  );

drop policy if exists "users select own participant records" on atum.conversation_participants;
create policy "users select normal participant records"
  on atum.conversation_participants for select
  using (atum.can_read_raw_conversation(conversation_id));

drop policy if exists "users select messages in own conversations" on atum.messages;
create policy "users select uncleared normal messages"
  on atum.messages for select
  using (atum.can_read_raw_message(conversation_id, created_at));

drop policy if exists "participants select message reactions" on atum.message_reactions;
create policy "participants select normal message reactions"
  on atum.message_reactions for select
  using (
    exists (
      select 1
      from atum.messages message
      where message.id = message_id
        and atum.can_read_raw_message(message.conversation_id, message.created_at)
    )
  );

create function atum.enforce_message_safety()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  sender_user_id uuid;
  peer_user_ids uuid[];
  peer_user_id uuid;
  target_mode atum.conversation_mode;
  user_participant_count integer;
  specialist_participant_count integer;
  anonymous_settings_count integer;
begin
  select conversation.mode into target_mode
  from atum.conversations conversation
  where conversation.id = new.conversation_id;

  if target_mode is null then
    raise exception 'conversation not found' using errcode = '23503';
  end if;

  -- UPDATE coverage exists only to keep anonymous identity-bearing fields
  -- constrained after insert. Normal-message updates retain their established
  -- behavior and are not retroactively treated as new sends across a block.
  if tg_op = 'UPDATE' and target_mode = 'normal' then
    return new;
  end if;

  if target_mode = 'anonymous' and new.sender_type <> 'user' then
    raise exception 'anonymous conversations do not allow AI or specialist messages'
      using errcode = '22023';
  end if;

  if new.sender_type <> 'user' then
    return new;
  end if;

  if new.sender_id !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' then
    raise exception 'invalid user sender' using errcode = '22023';
  end if;
  sender_user_id := new.sender_id::uuid;

  if not exists (
    select 1
    from atum.conversation_participants participant
    where participant.conversation_id = new.conversation_id
      and participant.participant_type = 'user'
      and participant.user_id = sender_user_id
  ) then
    raise exception 'message sender is not a participant' using errcode = '42501';
  end if;

  select coalesce(array_agg(participant.user_id order by participant.user_id), '{}'::uuid[])
    into peer_user_ids
  from atum.conversation_participants participant
  where participant.conversation_id = new.conversation_id
    and participant.participant_type = 'user'
    and participant.user_id <> sender_user_id;

  foreach peer_user_id in array peer_user_ids loop
    perform pg_advisory_xact_lock(hashtextextended(
      least(sender_user_id::text, peer_user_id::text) || ':' ||
      greatest(sender_user_id::text, peer_user_id::text),
      0
    ));
  end loop;

  if atum.conversation_has_block(new.conversation_id, sender_user_id) then
    raise exception 'interaction_blocked' using errcode = 'P0001';
  end if;

  if new.forwarded_from_message_id is not null and exists (
    select 1
    from atum.messages source_message
    join atum.conversations source_conversation
      on source_conversation.id = source_message.conversation_id
    where source_message.id = new.forwarded_from_message_id
      and source_conversation.mode = 'anonymous'
  ) then
    raise exception 'anonymous messages cannot leave their conversation'
      using errcode = '22023';
  end if;

  if target_mode = 'anonymous' then
    select
      count(*) filter (where participant.participant_type = 'user'),
      count(*) filter (where participant.participant_type = 'specialist')
      into user_participant_count, specialist_participant_count
    from atum.conversation_participants participant
    where participant.conversation_id = new.conversation_id;

    select count(*) into anonymous_settings_count
    from atum.conversation_participant_settings settings
    where settings.conversation_id = new.conversation_id
      and settings.anon_key is not null;

    if user_participant_count <> 2 or specialist_participant_count <> 0
      or anonymous_settings_count <> 2
      or new.kind <> 'text'
      or new.payload is not null
      or new.forwarded_from_message_id is not null
      or coalesce(new.metadata, '{}'::jsonb) - 'client_message_id' - 'locale' <> '{}'::jsonb
    then
      raise exception 'invalid anonymous message' using errcode = '22023';
    end if;
  end if;

  return new;
end;
$$;

revoke all on function atum.enforce_message_safety() from public, anon, authenticated;

create trigger messages_00_enforce_safety
  before insert or update of conversation_id, sender_type, sender_id, kind, payload, metadata, forwarded_from_message_id
  on atum.messages
  for each row execute function atum.enforce_message_safety();

create function atum.enforce_reaction_safety()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if exists (
    select 1
    from atum.messages message
    join atum.conversations conversation on conversation.id = message.conversation_id
    where message.id = new.message_id and conversation.mode = 'anonymous'
  ) then
    raise exception 'anonymous conversations do not allow reactions'
      using errcode = '22023';
  end if;
  return new;
end;
$$;

revoke all on function atum.enforce_reaction_safety() from public, anon, authenticated;

create trigger message_reactions_enforce_safety
  before insert or update of message_id on atum.message_reactions
  for each row execute function atum.enforce_reaction_safety();

-- Keep the established normal limit and reserve a conservative tighter limit
-- for anonymous mode. It is dormant until a later provider checkpoint enables
-- an allowlisted policy and creation route.
create or replace function atum.enforce_message_rate_limit()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  verdict record;
  target_mode atum.conversation_mode;
  target_limit integer;
  bucket_prefix text;
begin
  if new.sender_type <> 'user' then
    return new;
  end if;

  select conversation.mode into target_mode
  from atum.conversations conversation
  where conversation.id = new.conversation_id;

  target_limit := case when target_mode = 'anonymous' then 6 else 12 end;
  bucket_prefix := case when target_mode = 'anonymous' then 'anonymous-message:' else 'message:' end;

  select * into verdict
  from atum.check_rate_limit(
    bucket_prefix || new.conversation_id::text || ':' || new.sender_id,
    target_limit,
    60
  );

  if not verdict.allowed then
    raise exception 'rate_limit_exceeded'
      using errcode = 'P0001',
            detail = json_build_object(
              'retry_after_seconds', verdict.retry_after_seconds
            )::text;
  end if;
  return new;
end;
$$;

drop trigger if exists messages_enforce_rate_limit on atum.messages;
create trigger messages_10_enforce_rate_limit
  before insert on atum.messages
  for each row execute function atum.enforce_message_rate_limit();

-- Existing direct conversations can no longer be opened or created across a
-- block. The message trigger remains the authoritative last line of defense.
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
    and conversation.mode = 'normal'
    and not exists (
      select 1 from atum.conversation_participants extra
      where extra.conversation_id = cp1.conversation_id and extra.id not in (cp1.id, cp2.id)
    )
  limit 1;

  if result_id is null then
    select display_name into owner_name from atum.handles where user_id = owner_id;
    select display_name into contact_name from atum.handles where user_id = contact_id;
    insert into atum.conversations (user_id) values (owner_id) returning id into result_id;
    insert into atum.conversation_participants
      (conversation_id, participant_type, user_id, display_name)
    values (result_id, 'user', owner_id, owner_name), (result_id, 'user', contact_id, contact_name);
  end if;
  return result_id;
end;
$$;

revoke all on function atum.ensure_direct_conversation(uuid, uuid) from public, anon, authenticated;
grant execute on function atum.ensure_direct_conversation(uuid, uuid) to service_role;

create function atum.set_conversation_block(
  actor_user_id uuid,
  target_conversation_id uuid,
  should_block boolean
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  peer_user_ids uuid[];
  peer_user_id uuid;
begin
  if not exists (
    select 1 from atum.conversation_participants participant
    where participant.conversation_id = target_conversation_id
      and participant.participant_type = 'user'
      and participant.user_id = actor_user_id
  ) then
    return null;
  end if;

  select array_agg(participant.user_id order by participant.user_id)
    into peer_user_ids
  from atum.conversation_participants participant
  where participant.conversation_id = target_conversation_id
    and participant.participant_type = 'user'
    and participant.user_id <> actor_user_id;

  if coalesce(cardinality(peer_user_ids), 0) <> 1 then
    return null;
  end if;
  peer_user_id := peer_user_ids[1];

  perform pg_advisory_xact_lock(hashtextextended(
    least(actor_user_id::text, peer_user_id::text) || ':' ||
    greatest(actor_user_id::text, peer_user_id::text),
    0
  ));

  if should_block then
    insert into atum.blocks (blocker_user_id, blocked_user_id)
    values (actor_user_id, peer_user_id)
    on conflict (blocker_user_id, blocked_user_id) do nothing;
  else
    delete from atum.blocks
    where blocker_user_id = actor_user_id and blocked_user_id = peer_user_id;
  end if;

  return jsonb_build_object('blocked', should_block);
end;
$$;

revoke all on function atum.set_conversation_block(uuid, uuid, boolean) from public, anon, authenticated;
grant execute on function atum.set_conversation_block(uuid, uuid, boolean) to service_role;

create function atum.report_conversation(
  actor_user_id uuid,
  target_conversation_id uuid,
  requested_report_id uuid,
  report_reason atum.report_reason,
  report_note text default null,
  target_message_id uuid default null,
  auto_block boolean default true
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  peer_user_ids uuid[];
  peer_user_id uuid;
  existing_report atum.reports%rowtype;
  report_id uuid;
begin
  if requested_report_id is null or char_length(coalesce(report_note, '')) > 2000 then
    raise exception 'invalid_report' using errcode = '22023';
  end if;

  -- The client key, not the peer pair, is the report idempotency domain.
  -- Serialize it before the pair lock so cross-conversation reuse deterministically
  -- becomes a replay/conflict rather than an uncaught unique violation.
  perform pg_advisory_xact_lock(hashtextextended(
    'report:' || actor_user_id::text || ':' || requested_report_id::text,
    0
  ));

  if not exists (
    select 1 from atum.conversation_participants participant
    where participant.conversation_id = target_conversation_id
      and participant.participant_type = 'user'
      and participant.user_id = actor_user_id
  ) then
    return null;
  end if;

  select array_agg(participant.user_id order by participant.user_id)
    into peer_user_ids
  from atum.conversation_participants participant
  where participant.conversation_id = target_conversation_id
    and participant.participant_type = 'user'
    and participant.user_id <> actor_user_id;

  if coalesce(cardinality(peer_user_ids), 0) <> 1 then
    return null;
  end if;
  peer_user_id := peer_user_ids[1];

  perform pg_advisory_xact_lock(hashtextextended(
    least(actor_user_id::text, peer_user_id::text) || ':' ||
    greatest(actor_user_id::text, peer_user_id::text),
    0
  ));

  if target_message_id is not null and not exists (
    select 1 from atum.messages message
    where message.id = target_message_id
      and message.conversation_id = target_conversation_id
  ) then
    raise exception 'invalid_report_message' using errcode = '22023';
  end if;

  select * into existing_report
  from atum.reports report
  where report.reporter_user_id = actor_user_id
    and report.client_report_id = requested_report_id;

  if found then
    if existing_report.conversation_id is distinct from target_conversation_id
      or existing_report.reported_user_id is distinct from peer_user_id
      or existing_report.message_id is distinct from target_message_id
      or existing_report.reason is distinct from report_reason
      or existing_report.note is distinct from nullif(trim(report_note), '')
      or existing_report.auto_blocked is distinct from auto_block
    then
      raise exception 'report_idempotency_conflict' using errcode = '23505';
    end if;
    return jsonb_build_object('report_id', existing_report.id, 'blocked', existing_report.auto_blocked);
  end if;

  insert into atum.reports (
    client_report_id, reporter_user_id, reported_user_id, conversation_id,
    message_id, reason, note, auto_blocked
  ) values (
    requested_report_id, actor_user_id, peer_user_id, target_conversation_id,
    target_message_id, report_reason, nullif(trim(report_note), ''), auto_block
  )
  returning id into report_id;

  if auto_block then
    insert into atum.blocks (blocker_user_id, blocked_user_id)
    values (actor_user_id, peer_user_id)
    on conflict (blocker_user_id, blocked_user_id) do nothing;
  end if;

  return jsonb_build_object('report_id', report_id, 'blocked', auto_block);
end;
$$;

revoke all on function atum.report_conversation(uuid, uuid, uuid, atum.report_reason, text, uuid, boolean)
  from public, anon, authenticated;
grant execute on function atum.report_conversation(uuid, uuid, uuid, atum.report_reason, text, uuid, boolean)
  to service_role;

drop policy if exists "conversation participants receive live events" on realtime.messages;
create policy "conversation participants receive live events"
  on realtime.messages for select
  to authenticated
  using (
    extension in ('broadcast', 'presence')
    and atum.can_use_conversation_live(
      atum.live_conversation_id(realtime.topic())
    )
  );

drop policy if exists "conversation participants send live events" on realtime.messages;
create policy "conversation participants send live events"
  on realtime.messages for insert
  to authenticated
  with check (
    extension in ('broadcast', 'presence')
    and atum.can_use_conversation_live(
      atum.live_conversation_id(realtime.topic())
    )
  );
