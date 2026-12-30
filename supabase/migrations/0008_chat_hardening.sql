-- Chat hardening is intentionally self-contained in the atum schema. The only
-- exception is Realtime authorization, whose policy table is owned by Supabase.

-- A conversation is shared history. Participants may archive their own view,
-- but neither participant may mutate or delete the shared conversation record.
drop policy if exists "users update own conversations" on atum.conversations;
drop policy if exists "users delete own conversations" on atum.conversations;
revoke update, delete on atum.conversations from authenticated;

-- Removing an account must not cascade-delete the counterpart's history. The
-- participant row for the deleted account can disappear; the conversation and
-- remaining participant/message history stay intact.
alter table atum.conversations
  alter column user_id drop not null,
  drop constraint conversations_user_id_fkey,
  add constraint conversations_user_id_fkey
    foreign key (user_id) references auth.users (id) on delete set null;

alter table atum.conversation_participants
  add column archived_at timestamptz;

drop policy if exists "users delete their participant record" on atum.conversation_participants;
revoke delete on atum.conversation_participants from authenticated;
grant update (archived_at) on atum.conversation_participants to authenticated;

-- Windowed counters live in Postgres so serverless instances and redeploys share
-- one limit. The table is service-only; browser sends reach it through the
-- message trigger below rather than through a user-callable RPC.
create table atum.rate_limits (
  bucket text not null,
  window_start timestamptz not null,
  count integer not null check (count > 0),
  primary key (bucket, window_start)
);

alter table atum.rate_limits enable row level security;
revoke all on atum.rate_limits from public, anon, authenticated;
grant select, insert, update, delete on atum.rate_limits to service_role;

create function atum.check_rate_limit(
  bucket_key text,
  limit_count integer,
  window_seconds integer
)
returns table (allowed boolean, remaining integer, retry_after_seconds integer)
language plpgsql
security definer
set search_path = ''
as $$
declare
  current_time timestamptz := clock_timestamp();
  current_window timestamptz;
  next_count integer;
begin
  if bucket_key is null or bucket_key = '' or char_length(bucket_key) > 256 then
    raise exception 'invalid rate-limit bucket' using errcode = '22023';
  end if;
  if limit_count < 1 or window_seconds < 1 or window_seconds > 86400 then
    raise exception 'invalid rate-limit configuration' using errcode = '22023';
  end if;

  current_window := to_timestamp(
    floor(extract(epoch from current_time) / window_seconds) * window_seconds
  );

  insert into atum.rate_limits as rate_limit (bucket, window_start, count)
  values (bucket_key, current_window, 1)
  on conflict (bucket, window_start)
  do update set count = rate_limit.count + 1
  returning count into next_count;

  -- Cheap opportunistic cleanup keeps this small even before the nightly cron
  -- exists. The explicit cron added later remains useful for dormant buckets.
  delete from atum.rate_limits
  where window_start < current_time - interval '1 day';

  allowed := next_count <= limit_count;
  remaining := greatest(limit_count - next_count, 0);
  retry_after_seconds := greatest(
    1,
    ceil(extract(epoch from current_window + make_interval(secs => window_seconds) - current_time))::integer
  );
  return next;
end;
$$;

revoke all on function atum.check_rate_limit(text, integer, integer) from public, anon, authenticated;
grant execute on function atum.check_rate_limit(text, integer, integer) to service_role;

-- Moon's proven human-chat limit: at most 12 user-authored messages per
-- conversation per fixed 60-second window. Enforcing it before INSERT closes
-- the direct PostgREST bypass that an API-route-only limiter would leave open.
create function atum.enforce_message_rate_limit()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  verdict record;
begin
  if new.sender_type <> 'user' then
    return new;
  end if;

  select * into verdict
  from atum.check_rate_limit(
    'message:' || new.conversation_id::text || ':' || new.sender_id,
    12,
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

revoke all on function atum.enforce_message_rate_limit() from public, anon, authenticated;

create trigger messages_enforce_rate_limit
  before insert on atum.messages
  for each row execute function atum.enforce_message_rate_limit();

-- Message arrival is also the authoritative server-time signal for roster
-- ordering. It revives only the recipients' archived views, never the sender's.
create function atum.after_message_insert_chat_housekeeping()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  update atum.conversation_participants
  set archived_at = null
  where conversation_id = new.conversation_id
    and user_id is not null
    and user_id::text <> new.sender_id
    and archived_at is not null;

  update atum.conversations
  set updated_at = now()
  where id = new.conversation_id;

  return new;
end;
$$;

revoke all on function atum.after_message_insert_chat_housekeeping() from public, anon, authenticated;

create trigger messages_chat_housekeeping
  after insert on atum.messages
  for each row execute function atum.after_message_insert_chat_housekeeping();

-- Reject malformed topics without ever casting attacker-controlled text to uuid.
create function atum.live_conversation_id(topic_name text)
returns uuid
language sql
immutable
set search_path = ''
as $$
  select case
    when topic_name ~* '^conversation:[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}:live$'
      then split_part(topic_name, ':', 2)::uuid
    else null
  end;
$$;

revoke all on function atum.live_conversation_id(text) from public, anon;
grant execute on function atum.live_conversation_id(text) to authenticated;

-- Realtime authorization applies to broadcast/presence messages. Ordinary
-- postgres_changes remain on conversation:{id} and are authorized by atum table
-- RLS, avoiding a private-channel cutover that could interrupt delivery.
drop policy if exists "conversation participants receive live events" on realtime.messages;
create policy "conversation participants receive live events"
  on realtime.messages for select
  to authenticated
  using (
    extension in ('broadcast', 'presence')
    and atum.is_conversation_participant(
      atum.live_conversation_id(realtime.topic())
    )
  );

drop policy if exists "conversation participants send live events" on realtime.messages;
create policy "conversation participants send live events"
  on realtime.messages for insert
  to authenticated
  with check (
    extension in ('broadcast', 'presence')
    and atum.is_conversation_participant(
      atum.live_conversation_id(realtime.topic())
    )
  );

