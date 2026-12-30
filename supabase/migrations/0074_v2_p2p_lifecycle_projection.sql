-- Additive S7.3 P2P lifecycle projection for atum.cloud-data/1.
--
-- The existing atum.local-macos.hosted-messaging/1 route and ledger remain
-- byte-compatible. Cloud changes use a separate body-free ledger consumed
-- through a thread-scoped service RPC. Realtime carries only a cursor hint.

alter table atum.messaging_attachments
  add column version integer not null default 1 check (version >= 1);

-- This is a derived current projection, never a second writable raw record.
create table atum.p2p_history_records (
  record_kind text not null check (record_kind in ('message', 'artifact')),
  record_id uuid not null,
  conversation_id uuid not null,
  revision bigint not null check (revision >= 1),
  generation bigint not null check (generation >= 1),
  lifecycle text not null check (lifecycle in ('active', 'deleted')),
  payload jsonb,
  provenance_source_id uuid,
  provenance_source_revision bigint check (
    provenance_source_revision is null or provenance_source_revision >= 1
  ),
  occurred_at timestamptz not null,
  recorded_at timestamptz not null default now(),
  primary key (record_kind, record_id),
  foreign key (conversation_id) references atum.conversations (id) on delete cascade,
  check (
    (lifecycle = 'active' and jsonb_typeof(payload) = 'object'
      and provenance_source_id is not null
      and provenance_source_revision is not null)
    or
    (lifecycle = 'deleted' and payload is null
      and provenance_source_id is null
      and provenance_source_revision is null)
  )
);

create index p2p_history_records_conversation_idx
  on atum.p2p_history_records (conversation_id, record_kind, record_id);

create index messaging_attachments_ready_message_idx
  on atum.messaging_attachments (message_id, id)
  where status = 'ready';

alter table atum.p2p_history_records enable row level security;
revoke all on atum.p2p_history_records from public, anon, authenticated;
grant all on atum.p2p_history_records to service_role;

-- Cloud history is separate from the frozen desktop v1 watermark ledger.
-- It stores only record identity/version metadata; payload is read from the
-- current projection so recall/delete immediately removes historical plaintext.
create table atum.p2p_history_change_ledger (
  change_id bigint generated always as identity primary key,
  conversation_id uuid not null references atum.conversations (id) on delete cascade,
  operation text not null check (operation in ('upsert', 'tombstone')),
  record_kind text not null check (record_kind in ('message', 'artifact')),
  record_id uuid not null,
  generation bigint not null check (generation >= 1),
  occurred_at timestamptz not null default now()
);

create index p2p_history_change_ledger_thread_cursor_idx
  on atum.p2p_history_change_ledger (conversation_id, change_id);

alter table atum.p2p_history_change_ledger enable row level security;
revoke all on atum.p2p_history_change_ledger from public, anon, authenticated;
grant all on atum.p2p_history_change_ledger to service_role;

alter table atum.desktop_messaging_cursors
  drop constraint desktop_messaging_cursors_cursor_kind_check;
alter table atum.desktop_messaging_cursors
  add constraint desktop_messaging_cursors_cursor_kind_check check (
    cursor_kind in ('sync', 'conversations', 'messages', 'search', 'p2p_history')
  ) not valid;
alter table atum.desktop_messaging_cursors
  validate constraint desktop_messaging_cursors_cursor_kind_check;

create function atum.p2p_history_utc(value timestamptz)
returns text
language sql
stable
set search_path = ''
as $$
  select to_char(value at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"');
$$;

create function atum.desktop_emit_p2p_history_change(
  target_record_kind text,
  target_record_id uuid,
  target_conversation_id uuid,
  target_revision bigint,
  target_lifecycle text,
  target_payload jsonb,
  target_provenance_source_id uuid,
  target_provenance_source_revision bigint,
  target_occurred_at timestamptz,
  send_realtime_hint boolean default true
)
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
  target_generation bigint;
  newest_change bigint;
  participant record;
begin
  if target_record_kind not in ('message', 'artifact')
     or target_record_id is null
     or target_conversation_id is null
     or target_revision is null or target_revision < 1
     or target_lifecycle not in ('active', 'deleted')
     or not exists (
       select 1 from atum.conversations conversation
       where conversation.id = target_conversation_id
         and conversation.mode = 'normal'
         and conversation.specialist is null
         and (select count(*) from atum.conversation_participants membership
              where membership.conversation_id = conversation.id
                and membership.participant_type = 'user'
                and membership.user_id is not null) = 2
     ) then
    return null;
  end if;

  if target_lifecycle = 'active' and (
    jsonb_typeof(target_payload) is distinct from 'object'
    or target_provenance_source_id is null
    or target_provenance_source_revision is null
    or target_provenance_source_revision < 1
  ) then
    raise exception 'invalid_request' using errcode = '22023';
  elsif target_lifecycle = 'deleted' then
    target_payload := null;
    target_provenance_source_id := null;
    target_provenance_source_revision := null;
  end if;

  -- Serialize before allocating the thread change ID. The transaction-scoped
  -- lock remains held through commit, so a later writer cannot publish a
  -- larger cursor before an earlier ID becomes visible.
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(
    'atum.p2p-history:' || target_conversation_id::text, 0
  ));

  insert into atum.p2p_history_records (
    record_kind, record_id, conversation_id, revision, generation, lifecycle,
    payload, provenance_source_id, provenance_source_revision, occurred_at
  ) values (
    target_record_kind, target_record_id, target_conversation_id,
    target_revision, 1, target_lifecycle, target_payload,
    target_provenance_source_id, target_provenance_source_revision,
    target_occurred_at
  )
  on conflict (record_kind, record_id) do update
  set conversation_id = excluded.conversation_id,
      revision = excluded.revision,
      generation = atum.p2p_history_records.generation + 1,
      lifecycle = excluded.lifecycle,
      payload = excluded.payload,
      provenance_source_id = excluded.provenance_source_id,
      provenance_source_revision = excluded.provenance_source_revision,
      occurred_at = excluded.occurred_at,
      recorded_at = now()
  returning generation into target_generation;

  insert into atum.p2p_history_change_ledger (
    conversation_id, operation, record_kind, record_id, generation, occurred_at
  ) values (
    target_conversation_id,
    case when target_lifecycle = 'active' then 'upsert' else 'tombstone' end,
    target_record_kind, target_record_id, target_generation, target_occurred_at
  ) returning change_id into newest_change;

  for participant in
    select distinct membership.user_id
    from atum.conversation_participants membership
    where membership.conversation_id = target_conversation_id
      and membership.participant_type = 'user'
      and membership.user_id is not null
  loop
    if send_realtime_hint then
      perform realtime.send(
        jsonb_build_object('cursor_hint', newest_change::text),
        'sync_available',
        'user:' || participant.user_id::text || ':messaging:v1',
        true
      );
    end if;
  end loop;

  return newest_change;
end;
$$;

create function atum.desktop_attachment_version_trigger()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.status is distinct from old.status
     or new.message_id is distinct from old.message_id then
    new.version := old.version + 1;
  end if;
  return new;
end;
$$;

create trigger messaging_attachments_version
  before update of status, message_id on atum.messaging_attachments
  for each row execute function atum.desktop_attachment_version_trigger();

create or replace function atum.desktop_messages_change_trigger()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  target_message atum.messages%rowtype;
  attachment record;
  target_lifecycle text;
  target_payload jsonb;
  target_occurred_at timestamptz := clock_timestamp();
begin
  target_message := coalesce(new, old);

  -- Preserve the frozen desktop v1 ledger for every message mutation.
  perform atum.desktop_append_messaging_change(
    target_message.conversation_id, 'message',
    case when tg_op = 'DELETE' then 'delete' else 'upsert' end,
    target_message.id::text,
    case when tg_op = 'DELETE' then null
      else jsonb_build_object('version', target_message.version) end
  );

  if tg_op = 'UPDATE'
     and new.content is not distinct from old.content
     and new.kind is not distinct from old.kind
     and new.recalled_at is not distinct from old.recalled_at
     and new.version is not distinct from old.version then
    return new;
  end if;

  if tg_op = 'DELETE' or target_message.recalled_at is not null then
    target_lifecycle := 'deleted';
    target_payload := null;
  elsif target_message.kind = 'text' and btrim(target_message.content) <> '' then
    target_lifecycle := 'active';
    target_payload := jsonb_build_object(
      'content', target_message.content,
      'kind', 'text'
    );
  else
    return coalesce(new, old);
  end if;

  perform atum.desktop_emit_p2p_history_change(
    'message', target_message.id, target_message.conversation_id,
    target_message.version, target_lifecycle, target_payload,
    case when target_lifecycle = 'active' then target_message.id else null end,
    case when target_lifecycle = 'active' then target_message.version else null end,
    target_occurred_at
  );

  -- Recall is the user-visible deletion boundary. Attached artifacts must be
  -- removed from the cloud replica in the same transaction even though their
  -- raw storage metadata remains for the later retention/delete slice.
  if tg_op = 'UPDATE'
     and old.recalled_at is null and new.recalled_at is not null then
    for attachment in
      select candidate.* from atum.messaging_attachments candidate
      where candidate.message_id = new.id and candidate.status = 'ready'
      order by candidate.id
    loop
      perform atum.desktop_emit_p2p_history_change(
        'artifact', attachment.id, new.conversation_id, attachment.version,
        'deleted', null, null, null, target_occurred_at
      );
    end loop;
  end if;

  return coalesce(new, old);
end;
$$;

create or replace function atum.desktop_attachments_change_trigger()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  target_attachment atum.messaging_attachments%rowtype;
  legacy_conversation_id uuid;
  target_conversation_id uuid;
  target_message_id uuid;
  target_message_version bigint;
  target_lifecycle text;
  target_payload jsonb;
  target_occurred_at timestamptz := clock_timestamp();
begin
  target_attachment := coalesce(new, old);
  target_message_id := coalesce(new.message_id, old.message_id);

  if target_message_id is not null then
    select message.conversation_id, message.version
      into legacy_conversation_id, target_message_version
    from atum.messages message where message.id = target_message_id;
  end if;

  target_conversation_id := legacy_conversation_id;

  if target_conversation_id is null then
    select record.conversation_id into target_conversation_id
    from atum.p2p_history_records record
    where record.record_kind = 'artifact'
      and record.record_id = target_attachment.id;
  end if;
  if target_conversation_id is null then return coalesce(new, old); end if;

  -- Preserve the frozen desktop v1 attachment operation/status semantics.
  if legacy_conversation_id is not null then
    perform atum.desktop_append_messaging_change(
      legacy_conversation_id, 'attachment',
      case when tg_op = 'DELETE' then 'delete' else 'upsert' end,
      target_attachment.id::text,
      case when tg_op = 'DELETE' then null
        else jsonb_build_object('status', target_attachment.status,
          'message_id', target_attachment.message_id) end
    );
  end if;

  if tg_op <> 'DELETE'
     and new.status = 'ready' and new.message_id is not null
     and exists (
       select 1 from atum.messages message
       where message.id = new.message_id and message.recalled_at is null
     ) then
    target_lifecycle := 'active';
    target_payload := jsonb_build_object(
      'resource_id', new.id::text,
      'title', new.filename,
      'type', 'attachment',
      'copy_mode', 'atum_copy',
      'content_type', new.content_type,
      'byte_size', new.byte_size,
      'sha256', new.sha256
    );
  else
    target_lifecycle := 'deleted';
    target_payload := null;
  end if;

  perform atum.desktop_emit_p2p_history_change(
    'artifact', target_attachment.id, target_conversation_id,
    target_attachment.version, target_lifecycle, target_payload,
    case when target_lifecycle = 'active' then target_message_id else null end,
    case when target_lifecycle = 'active' then target_message_version else null end,
    target_occurred_at
  );

  return coalesce(new, old);
end;
$$;

-- Bounded source backfill. Deployment must drain this in separate committed
-- calls before activating the route; the migration itself never scans history.
create function atum.desktop_backfill_p2p_history(requested_limit integer)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  source record;
  attachment record;
  processed integer := 0;
  target_lifecycle text;
begin
  if requested_limit not between 1 and 1000 then
    raise exception 'invalid_request' using errcode = '22023';
  end if;

  for source in
    select message.*
    from atum.messages message
    join atum.conversations conversation on conversation.id = message.conversation_id
    where conversation.mode = 'normal'
      and conversation.specialist is null
      and (select count(*) from atum.conversation_participants membership
           where membership.conversation_id = conversation.id
             and membership.participant_type = 'user'
             and membership.user_id is not null) = 2
      and message.kind = 'text'
      and (message.recalled_at is not null or btrim(message.content) <> '')
      and not exists (
        select 1 from atum.p2p_history_records record
        where record.record_kind = 'message' and record.record_id = message.id
      )
    order by message.id
    limit requested_limit
  loop
    target_lifecycle := case when source.recalled_at is null then 'active' else 'deleted' end;
    perform atum.desktop_emit_p2p_history_change(
      'message', source.id, source.conversation_id, source.version,
      target_lifecycle,
      case when target_lifecycle = 'active' then
        jsonb_build_object('content', source.content, 'kind', 'text') else null end,
      case when target_lifecycle = 'active' then source.id else null end,
      case when target_lifecycle = 'active' then source.version else null end,
      coalesce(source.edited_at, source.recalled_at, source.created_at),
      false
    );

    processed := processed + 1;
  end loop;

  -- Artifacts are separate bounded work items. A message may already have been
  -- projected by a post-migration edit while an older ready attachment is still
  -- absent, so attachment convergence cannot depend on a missing message row.
  for attachment in
    select candidate.*, message.conversation_id, message.version as message_version,
      message.recalled_at
    from atum.messaging_attachments candidate
    join atum.messages message on message.id = candidate.message_id
    join atum.conversations conversation on conversation.id = message.conversation_id
    where conversation.mode = 'normal'
      and conversation.specialist is null
      and (select count(*) from atum.conversation_participants membership
           where membership.conversation_id = conversation.id
             and membership.participant_type = 'user'
             and membership.user_id is not null) = 2
      and message.kind = 'text'
      and (message.recalled_at is not null or btrim(message.content) <> '')
      and candidate.status = 'ready'
      and not exists (
        select 1 from atum.p2p_history_records record
        where record.record_kind = 'artifact' and record.record_id = candidate.id
      )
    order by candidate.id
    limit requested_limit - processed
  loop
    target_lifecycle := case when attachment.recalled_at is null then 'active' else 'deleted' end;
    perform atum.desktop_emit_p2p_history_change(
      'artifact', attachment.id, attachment.conversation_id, attachment.version,
      target_lifecycle,
      case when target_lifecycle = 'active' then jsonb_build_object(
        'resource_id', attachment.id::text,
        'title', attachment.filename,
        'type', 'attachment',
        'copy_mode', 'atum_copy',
        'content_type', attachment.content_type,
        'byte_size', attachment.byte_size,
        'sha256', attachment.sha256
      ) else null end,
      case when target_lifecycle = 'active' then attachment.message_id else null end,
      case when target_lifecycle = 'active' then attachment.message_version else null end,
      coalesce(attachment.verified_at, attachment.updated_at, attachment.created_at),
      false
    );
    processed := processed + 1;
  end loop;

  return processed;
end;
$$;

create function atum.desktop_p2p_history_sync_v1(
  actor_user_id uuid,
  target_conversation_id uuid,
  requested_cursor uuid,
  requested_limit integer
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  after_change bigint := 0;
  next_change bigint;
  next_token uuid;
  changes jsonb;
  more boolean;
begin
  if actor_user_id is null or target_conversation_id is null
     or requested_limit not between 1 and 500 then
    raise exception 'invalid_request' using errcode = '22023';
  end if;
  if not atum.desktop_is_conversation_member(actor_user_id, target_conversation_id)
     or not exists (
       select 1 from atum.conversations conversation
       where conversation.id = target_conversation_id
         and conversation.mode = 'normal'
         and conversation.specialist is null
         and (select count(*) from atum.conversation_participants membership
              where membership.conversation_id = conversation.id
                and membership.participant_type = 'user'
                and membership.user_id is not null) = 2
     ) then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  if exists (
    select 1 from atum.messages message
    where message.conversation_id = target_conversation_id
      and message.kind = 'text'
      and (message.recalled_at is not null or btrim(message.content) <> '')
      and not exists (
        select 1 from atum.p2p_history_records record
        where record.record_kind = 'message' and record.record_id = message.id
      )
  ) or exists (
    select 1
    from atum.messaging_attachments attachment
    join atum.messages message on message.id = attachment.message_id
    where message.conversation_id = target_conversation_id
      and message.kind = 'text'
      and (message.recalled_at is not null or btrim(message.content) <> '')
      and attachment.status = 'ready'
      and not exists (
        select 1 from atum.p2p_history_records record
        where record.record_kind = 'artifact' and record.record_id = attachment.id
      )
  ) then
    raise exception 'sync_backfill_required' using errcode = 'P0001';
  end if;

  if requested_cursor is not null then
    select (position ->> 'change_id')::bigint into after_change
    from atum.desktop_messaging_cursors candidate
    where candidate.token = requested_cursor
      and candidate.user_id = desktop_p2p_history_sync_v1.actor_user_id
      and candidate.cursor_kind = 'p2p_history'
      and candidate.position ->> 'conversation_id' = target_conversation_id::text
      and candidate.expires_at > now();
    if not found then
      raise exception 'sync_cursor_expired' using errcode = 'P0001';
    end if;
  end if;

  select coalesce(jsonb_agg(
    jsonb_build_object(
      'change_id', source.change_id,
      'operation', case when source.lifecycle = 'active' then 'upsert' else 'tombstone' end
    ) || case source.lifecycle
      when 'active' then jsonb_build_object('record', jsonb_build_object(
        'record_id', source.record_id,
        'record_kind', source.record_kind,
        'scope', jsonb_build_object('kind', 'p2p_thread', 'id', target_conversation_id),
        'revision', source.revision,
        'generation', source.current_generation,
        'lifecycle', 'active',
        'payload', source.payload,
        'provenance', jsonb_build_object(
          'source_kind', 'message',
          'source_id', source.provenance_source_id,
          'source_revision', source.provenance_source_revision
        ),
        'occurred_at', atum.p2p_history_utc(source.record_occurred_at),
        'recorded_at', atum.p2p_history_utc(source.recorded_at),
        'untrusted_input', true
      ))
      else jsonb_build_object('tombstone', jsonb_build_object(
        'record_id', source.record_id,
        'record_kind', source.record_kind,
        'scope', jsonb_build_object('kind', 'p2p_thread', 'id', target_conversation_id),
        'generation', source.current_generation,
        'lifecycle', 'deleted'
      ))
    end
    order by source.change_id
  ), '[]'::jsonb), max(source.change_id)
  into changes, next_change
  from (
    select candidate.change_id, record.record_id, record.record_kind,
      record.revision, record.generation as current_generation, record.lifecycle,
      record.payload, record.provenance_source_id, record.provenance_source_revision,
      record.occurred_at as record_occurred_at, record.recorded_at
    from atum.p2p_history_change_ledger candidate
    join atum.p2p_history_records record
      on record.record_kind = candidate.record_kind and record.record_id = candidate.record_id
    where candidate.conversation_id = target_conversation_id
      and candidate.change_id > after_change
    order by candidate.change_id
    limit requested_limit
  ) source;

  next_change := coalesce(next_change, after_change);
  select exists (
    select 1 from atum.p2p_history_change_ledger candidate
    where candidate.conversation_id = target_conversation_id
      and candidate.change_id > next_change
  ) into more;

  insert into atum.desktop_messaging_cursors (user_id, cursor_kind, position)
  values (
    actor_user_id, 'p2p_history',
    jsonb_build_object(
      'change_id', next_change,
      'conversation_id', target_conversation_id,
      'contract', 'atum.cloud-data/1'
    )
  ) returning token into next_token;

  return jsonb_build_object(
    'contract', 'atum.cloud-data/1',
    'changes', changes,
    'next_cursor_token', next_token,
    'has_more', more,
    'server_time', atum.p2p_history_utc(clock_timestamp())
  );
end;
$$;

revoke all on function atum.p2p_history_utc(timestamptz)
  from public, anon, authenticated, service_role;
revoke all on function atum.desktop_emit_p2p_history_change(
  text, uuid, uuid, bigint, text, jsonb, uuid, bigint, timestamptz, boolean
) from public, anon, authenticated, service_role;
revoke all on function atum.desktop_attachment_version_trigger()
  from public, anon, authenticated, service_role;
revoke all on function atum.desktop_backfill_p2p_history(integer)
  from public, anon, authenticated;
grant execute on function atum.desktop_backfill_p2p_history(integer)
  to service_role;
revoke all on function atum.desktop_p2p_history_sync_v1(uuid, uuid, uuid, integer)
  from public, anon, authenticated;
grant execute on function atum.desktop_p2p_history_sync_v1(uuid, uuid, uuid, integer)
  to service_role;

comment on function atum.desktop_p2p_history_sync_v1(uuid, uuid, uuid, integer) is
  'Thread-scoped atum.cloud-data/1 projection; actor is derived from a verified bearer by the hosted route.';
