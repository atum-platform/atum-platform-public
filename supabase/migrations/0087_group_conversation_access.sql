-- G1 current-membership integration. Group creation remains disabled.
-- Keep legacy authority for direct/anonymous rooms; groups use current access.


create or replace function atum.is_conversation_participant(target_conversation_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select atum.account_membership_data_access_allowed() and exists (
    select 1
    from atum.conversation_participants participant
    where participant.conversation_id = target_conversation_id
      and participant.user_id = (select auth.uid())
      and participant.left_at is null
  );
$$;

create or replace function atum.can_read_raw_conversation(target_conversation_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select atum.account_membership_data_access_allowed() and exists (
    select 1
    from atum.conversations conversation
    join atum.conversation_participants participant
      on participant.conversation_id = conversation.id
      and participant.user_id = (select auth.uid())
      and participant.left_at is null
    where conversation.id = target_conversation_id
      and conversation.mode = 'normal'
  );
$$;

create or replace function atum.can_read_raw_message(
  target_conversation_id uuid,
  message_created_at timestamptz
)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select atum.account_membership_data_access_allowed() and exists (
    select 1
    from atum.conversations conversation
    join atum.conversation_participants participant
      on participant.conversation_id = conversation.id
      and participant.user_id = (select auth.uid())
      and participant.left_at is null
    left join atum.conversation_participant_settings settings
      on settings.conversation_id = participant.conversation_id
      and settings.user_id = participant.user_id
    where conversation.id = target_conversation_id
      and conversation.mode = 'normal'
      and (conversation.kind = 'group' or settings.cleared_at is null or message_created_at > settings.cleared_at)
  );
$$;



create or replace function atum.desktop_is_conversation_member(actor_user_id uuid, target_conversation_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from atum.conversation_participants participant
    join atum.conversations conversation on conversation.id = participant.conversation_id
    where participant.conversation_id = target_conversation_id
      and participant.participant_type = 'user'
      and participant.user_id = actor_user_id
      and participant.left_at is null
      and conversation.mode = 'normal'
      and not exists (select 1 from atum_private.account_membership_runtime_settings s
        where s.singleton and s.data_access_enforced and not exists (select 1 from atum.account_memberships m
          where m.user_id = actor_user_id and m.status = 'active'))
  );
$$;

drop policy "users select own normal conversations" on atum.conversations;
create policy "users select own normal conversations" on atum.conversations for select using (
  mode = 'normal' and ((kind <> 'group' and (select auth.uid()) = user_id)
    or atum.is_conversation_participant(id))
);

create or replace function atum.can_use_conversation_live(target_conversation_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select atum.account_membership_data_access_allowed() and exists (
    select 1
    from atum.conversations conversation
    join atum.conversation_participants mine
      on mine.conversation_id = conversation.id
      and mine.user_id = (select auth.uid())
    where conversation.id = target_conversation_id
      and conversation.mode = 'normal' and conversation.kind <> 'group'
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

create or replace function atum.desktop_can_use_typing(target_conversation_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select not exists (select 1 from atum.conversations c where c.id = target_conversation_id and c.kind = 'group')
    and atum.account_membership_data_access_allowed()
    and target_conversation_id is not null
    and atum.desktop_is_conversation_member((select auth.uid()), target_conversation_id);
$$;

create or replace function atum.can_receive_conversation_safety(target_conversation_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select not exists (select 1 from atum.conversations c where c.id = target_conversation_id and c.kind = 'group')
    and atum.account_membership_data_access_allowed() and exists (
    select 1
    from atum.conversation_participants participant
    where participant.conversation_id = target_conversation_id
      and participant.participant_type = 'user'
      and participant.user_id = (select auth.uid())
  );
$$;

create function atum.is_group_conversation(target_conversation_id uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists(select 1 from atum.conversations c where c.id = target_conversation_id and c.kind = 'group');
$$;
revoke all on function atum.is_group_conversation(uuid) from public, anon;
grant execute on function atum.is_group_conversation(uuid) to authenticated, service_role;
create policy group_messages_insert_service_only on atum.messages as restrictive for insert to authenticated
  with check (not atum.is_group_conversation(conversation_id));
create policy group_messages_update_service_only on atum.messages as restrictive for update to authenticated
  using (not atum.is_group_conversation(conversation_id)) with check (not atum.is_group_conversation(conversation_id));
create policy group_messages_delete_service_only on atum.messages as restrictive for delete to authenticated
  using (not atum.is_group_conversation(conversation_id));


create or replace function atum.desktop_append_messaging_change(
  target_conversation_id uuid,
  target_entity text,
  target_operation text,
  target_entity_id text,
  target_value jsonb default null
)
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
  newest_change bigint;
  participant record;
begin
  for participant in
    select distinct cp.user_id
    from atum.conversation_participants cp
    where cp.conversation_id = target_conversation_id
      and cp.left_at is null
      and cp.participant_type = 'user' and cp.user_id is not null
  loop
    insert into atum.messaging_change_ledger (
      user_id, entity, operation, entity_id, conversation_id, value
    ) values (
      participant.user_id, target_entity, target_operation, target_entity_id,
      target_conversation_id, target_value
    ) returning change_id into newest_change;
    perform realtime.send(
      jsonb_build_object('cursor_hint', newest_change::text),
      'sync_available',
      'user:' || participant.user_id::text || ':messaging:v1',
      true
    );
  end loop;
  return newest_change;
end;
$$;

create or replace function atum.desktop_sync(
  actor_user_id uuid,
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
  if requested_limit not between 1 and 500 then raise exception 'invalid_request' using errcode = '22023'; end if;
  if requested_cursor is not null then
    select (position ->> 'change_id')::bigint into after_change
    from atum.desktop_messaging_cursors candidate
    where candidate.token = requested_cursor
      and candidate.user_id = desktop_sync.actor_user_id
      and candidate.cursor_kind = 'sync' and candidate.expires_at > now();
    if not found then raise exception 'sync_cursor_expired' using errcode = 'P0001'; end if;
  end if;
  select coalesce(jsonb_agg(jsonb_build_object(
    'change_id', source.change_id::text,
    'entity', case when source.revoked then 'conversation' else source.entity end,
    'operation', case when source.revoked then 'delete' else source.operation end,
    'entity_id', case when source.revoked then source.conversation_id::text else source.entity_id end,
    'conversation_id', source.conversation_id,
    'value', case when source.revoked then null else source.value end, 'occurred_at', source.occurred_at
  ) order by source.change_id), '[]'::jsonb), max(source.change_id)
  into changes, next_change
  from (
    select candidate.*, (atum.is_group_conversation(candidate.conversation_id)
      and not atum.desktop_is_conversation_member(actor_user_id, candidate.conversation_id)) as revoked
    from atum.messaging_change_ledger candidate
    where candidate.user_id = desktop_sync.actor_user_id and candidate.change_id > after_change
    order by candidate.change_id limit requested_limit
  ) source;
  next_change := coalesce(next_change, after_change);
  select exists (
    select 1 from atum.messaging_change_ledger candidate
    where candidate.user_id = desktop_sync.actor_user_id and candidate.change_id > next_change
  ) into more;
  insert into atum.desktop_messaging_cursors (user_id, cursor_kind, position)
  values (actor_user_id, 'sync', jsonb_build_object('change_id', next_change))
  returning token into next_token;
  return jsonb_build_object('changes', changes, 'next_cursor_token', next_token,
    'has_more', more, 'server_time', now());
end;
$$;

alter table atum.messaging_change_ledger drop constraint messaging_change_ledger_entity_check;
alter table atum.messaging_change_ledger add constraint messaging_change_ledger_entity_check
  check (entity in ('conversation','participant','message','reaction','read_state','attachment','membership_event'));
create function atum.group_event_change_trigger()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  perform atum.desktop_append_messaging_change(new.conversation_id, 'membership_event', 'upsert', new.id::text, to_jsonb(new));
  if new.kind in ('member_removed','member_left','account_deleted') and new.subject_user_id is not null then
    -- One final content-free hint. Future fanout excludes this participant.
    insert into atum.messaging_change_ledger(user_id,entity,operation,entity_id,conversation_id,value)
      values(new.subject_user_id,'conversation','delete',new.conversation_id::text,new.conversation_id,null);
    perform realtime.send('{}'::jsonb,'sync_available','user:' || new.subject_user_id::text || ':messaging:v1',true);
  end if;
  return new;
end; $$;
revoke all on function atum.group_event_change_trigger() from public, anon, authenticated, service_role;
create trigger group_events_sync after insert on atum.conversation_membership_events
  for each row execute function atum.group_event_change_trigger();


create or replace function atum.desktop_emit_p2p_history_change(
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
         and conversation.mode = 'normal' and conversation.kind = 'direct'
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

create or replace function atum.desktop_backfill_p2p_history(requested_limit integer)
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
    where conversation.mode = 'normal' and conversation.kind = 'direct'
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
    where conversation.mode = 'normal' and conversation.kind = 'direct'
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

create or replace function atum.desktop_p2p_history_sync_v1(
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
         and conversation.mode = 'normal' and conversation.kind = 'direct'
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

create function atum.group_assert_writable(actor_user_id uuid, target_conversation_id uuid)
returns void language plpgsql security definer set search_path = '' as $$
begin
  if not atum.is_group_conversation(target_conversation_id) then return; end if;
  perform atum.lock_group_conversation(target_conversation_id);
  if not atum.desktop_is_conversation_member(actor_user_id,target_conversation_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if exists(select 1 from atum.conversations c where c.id = target_conversation_id and c.retired_at is not null) then
    raise exception 'group_retired' using errcode = '55000';
  end if;
end; $$;
revoke all on function atum.group_assert_writable(uuid,uuid) from public,anon,authenticated,service_role;


create or replace function atum.desktop_send_message(
  actor_user_id uuid,
  target_conversation_id uuid,
  requested_client_message_id uuid,
  message_content text,
  message_locale text,
  target_reply_to_message_id uuid,
  target_attachment_ids uuid[],
  normalized_request_fingerprint text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  existing atum.messages%rowtype;
  created atum.messages%rowtype;
  attachment_count integer;
begin
  perform atum.group_assert_writable(actor_user_id, target_conversation_id);
  if atum.is_group_conversation(target_conversation_id) and coalesce(cardinality(target_attachment_ids),0) > 0 then
    raise exception 'group_media_unavailable' using errcode = '55000';
  end if;
  if actor_user_id is null or requested_client_message_id is null
    or char_length(btrim(coalesce(message_content, ''))) = 0
    or char_length(message_content) > 20000
    or message_locale not in ('vi', 'en')
    or normalized_request_fingerprint !~ '^[0-9a-f]{64}$'
    or coalesce(cardinality(target_attachment_ids), 0) > 10
  then raise exception 'invalid_request' using errcode = '22023'; end if;
  if not atum.desktop_is_conversation_member(actor_user_id, target_conversation_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(
    'desktop-message:' || actor_user_id::text || ':' || target_conversation_id::text || ':' || requested_client_message_id::text, 0
  ));
  select * into existing from atum.messages message
  where message.conversation_id = target_conversation_id
    and message.sender_type = 'user' and message.sender_id = actor_user_id::text
    and message.client_message_id = requested_client_message_id;
  if found then
    if existing.request_fingerprint is distinct from normalized_request_fingerprint then
      raise exception 'idempotency_conflict' using errcode = '23505';
    end if;
    return jsonb_build_object('message', atum.desktop_message_json(existing.id), 'replayed', true);
  end if;
  if target_reply_to_message_id is not null and not exists (
    select 1 from atum.messages reply
    where reply.id = target_reply_to_message_id and reply.conversation_id = target_conversation_id
  ) then raise exception 'invalid_request' using errcode = '22023'; end if;
  select count(*) into attachment_count from atum.messaging_attachments attachment
  where attachment.id = any(coalesce(target_attachment_ids, '{}'::uuid[]))
    and attachment.uploader_user_id = actor_user_id
    and attachment.status = 'ready' and attachment.message_id is null;
  if attachment_count <> coalesce(cardinality(target_attachment_ids), 0) then
    raise exception 'upload_invalid' using errcode = '22023';
  end if;
  insert into atum.messages (
    conversation_id, sender_type, sender_id, content, metadata,
    reply_to_message_id, client_message_id, request_fingerprint
  ) values (
    target_conversation_id, 'user', actor_user_id::text, message_content,
    jsonb_build_object('locale', message_locale, 'client_message_id', requested_client_message_id),
    target_reply_to_message_id, requested_client_message_id, normalized_request_fingerprint
  ) returning * into created;
  update atum.messaging_attachments set message_id = created.id, updated_at = now()
  where id = any(coalesce(target_attachment_ids, '{}'::uuid[]));
  return jsonb_build_object('message', atum.desktop_message_json(created.id), 'replayed', false);
end;
$$;

create or replace function atum.desktop_edit_message(
  actor_user_id uuid,
  target_message_id uuid,
  message_content text,
  expected_message_version integer,
  requested_operation_id uuid,
  normalized_request_fingerprint text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  operation atum.desktop_messaging_operations%rowtype;
  message atum.messages%rowtype;
  result jsonb;
begin
  perform atum.group_assert_writable(actor_user_id, (select m.conversation_id from atum.messages m where m.id = target_message_id));
  if actor_user_id is null or requested_operation_id is null
    or expected_message_version < 1 or char_length(btrim(coalesce(message_content, ''))) = 0
    or char_length(message_content) > 20000 or normalized_request_fingerprint !~ '^[0-9a-f]{64}$'
  then raise exception 'invalid_request' using errcode = '22023'; end if;
  perform pg_advisory_xact_lock(hashtextextended('desktop-operation:' || actor_user_id::text || ':' || requested_operation_id::text, 0));
  select * into operation from atum.desktop_messaging_operations candidate
  where candidate.actor_user_id = desktop_edit_message.actor_user_id
    and candidate.operation_id = requested_operation_id;
  if found then
    if operation.operation_kind <> 'edit_message' or operation.request_fingerprint <> normalized_request_fingerprint then
      raise exception 'idempotency_conflict' using errcode = '23505';
    end if;
    return operation.result || jsonb_build_object('replayed', true);
  end if;
  select * into message from atum.messages candidate where candidate.id = target_message_id for update;
  if message.id is null then raise exception 'not_found' using errcode = 'P0002'; end if;
  if message.sender_type <> 'user' or message.sender_id <> actor_user_id::text
    or not atum.desktop_is_conversation_member(actor_user_id, message.conversation_id)
  then raise exception 'forbidden' using errcode = '42501'; end if;
  if message.recalled_at is not null then raise exception 'version_conflict' using errcode = '40001'; end if;
  if message.version <> expected_message_version then raise exception 'version_conflict' using errcode = '40001'; end if;
  insert into atum.message_edit_history (message_id, version, content, edited_by_user_id)
  values (message.id, message.version, message.content, actor_user_id);
  update atum.messages set content = message_content, version = version + 1, edited_at = now()
  where id = message.id;
  result := jsonb_build_object('message', atum.desktop_message_json(message.id), 'replayed', false);
  insert into atum.desktop_messaging_operations values (
    actor_user_id, requested_operation_id, 'edit_message', normalized_request_fingerprint, result, now()
  );
  return result;
end;
$$;

create or replace function atum.desktop_recall_message(
  actor_user_id uuid,
  target_message_id uuid,
  expected_message_version integer,
  requested_operation_id uuid,
  normalized_request_fingerprint text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  operation atum.desktop_messaging_operations%rowtype;
  message atum.messages%rowtype;
  result jsonb;
begin
  perform atum.group_assert_writable(actor_user_id, (select m.conversation_id from atum.messages m where m.id = target_message_id));
  perform pg_advisory_xact_lock(hashtextextended('desktop-operation:' || actor_user_id::text || ':' || requested_operation_id::text, 0));
  select * into operation from atum.desktop_messaging_operations candidate
  where candidate.actor_user_id = desktop_recall_message.actor_user_id
    and candidate.operation_id = requested_operation_id;
  if found then
    if operation.operation_kind <> 'recall_message' or operation.request_fingerprint <> normalized_request_fingerprint then
      raise exception 'idempotency_conflict' using errcode = '23505'; end if;
    return operation.result || jsonb_build_object('replayed', true);
  end if;
  select * into message from atum.messages candidate where candidate.id = target_message_id for update;
  if message.id is null then raise exception 'not_found' using errcode = 'P0002'; end if;
  if message.sender_type <> 'user' or message.sender_id <> actor_user_id::text
    or not atum.desktop_is_conversation_member(actor_user_id, message.conversation_id)
  then raise exception 'forbidden' using errcode = '42501'; end if;
  if message.version <> expected_message_version then raise exception 'version_conflict' using errcode = '40001'; end if;
  if message.recalled_at is null then
    update atum.messages set content = '', recalled_at = now(), version = version + 1 where id = message.id;
  end if;
  result := jsonb_build_object('message', atum.desktop_message_json(message.id), 'replayed', false);
  insert into atum.desktop_messaging_operations values (
    actor_user_id, requested_operation_id, 'recall_message', normalized_request_fingerprint, result, now()
  );
  return result;
end;
$$;

create or replace function atum.desktop_put_reaction(
  actor_user_id uuid,
  target_message_id uuid,
  reaction_emoji text,
  should_exist boolean,
  requested_operation_id uuid,
  normalized_request_fingerprint text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  operation atum.desktop_messaging_operations%rowtype;
  message_conversation_id uuid;
  reaction atum.message_reactions%rowtype;
  result jsonb;
begin
  perform atum.group_assert_writable(actor_user_id, (select m.conversation_id from atum.messages m where m.id = target_message_id));
  if char_length(reaction_emoji) not between 1 and 16 then raise exception 'invalid_request' using errcode = '22023'; end if;
  perform pg_advisory_xact_lock(hashtextextended('desktop-operation:' || actor_user_id::text || ':' || requested_operation_id::text, 0));
  select * into operation from atum.desktop_messaging_operations candidate
  where candidate.actor_user_id = desktop_put_reaction.actor_user_id
    and candidate.operation_id = requested_operation_id;
  if found then
    if operation.operation_kind <> (case when should_exist then 'put_reaction' else 'delete_reaction' end)
      or operation.request_fingerprint <> normalized_request_fingerprint
    then raise exception 'idempotency_conflict' using errcode = '23505'; end if;
    return operation.result || jsonb_build_object('replayed', true);
  end if;
  select candidate.conversation_id into message_conversation_id
  from atum.messages candidate where candidate.id = target_message_id;
  if message_conversation_id is null then raise exception 'not_found' using errcode = 'P0002'; end if;
  if not atum.desktop_is_conversation_member(actor_user_id, message_conversation_id) then
    raise exception 'forbidden' using errcode = '42501'; end if;
  if should_exist then
    insert into atum.message_reactions (message_id, user_id, emoji)
    values (target_message_id, actor_user_id, reaction_emoji)
    on conflict (message_id, user_id, emoji) do update set emoji = excluded.emoji
    returning * into reaction;
    result := jsonb_build_object('reaction', jsonb_build_object(
      'id', reaction.id, 'message_id', reaction.message_id, 'user_id', reaction.user_id,
      'emoji', reaction.emoji, 'created_at', reaction.created_at
    ), 'replayed', false);
  else
    delete from atum.message_reactions candidate
    where candidate.message_id = target_message_id
      and candidate.user_id = desktop_put_reaction.actor_user_id
      and candidate.emoji = reaction_emoji;
    result := jsonb_build_object('removed', true, 'replayed', false);
  end if;
  insert into atum.desktop_messaging_operations values (
    actor_user_id, requested_operation_id,
    (case when should_exist then 'put_reaction' else 'delete_reaction' end),
    normalized_request_fingerprint, result, now()
  );
  return result;
end;
$$;

create or replace function atum.desktop_mark_read(
  actor_user_id uuid,
  target_conversation_id uuid,
  through_message_id uuid,
  requested_operation_id uuid,
  normalized_request_fingerprint text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  operation atum.desktop_messaging_operations%rowtype;
  participant atum.conversation_participants%rowtype;
  target_message atum.messages%rowtype;
  current_message atum.messages%rowtype;
  result jsonb;
begin
  perform atum.lock_group_conversation(target_conversation_id);
  if atum.is_group_conversation(target_conversation_id) and not atum.desktop_is_conversation_member(actor_user_id,target_conversation_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('desktop-operation:' || actor_user_id::text || ':' || requested_operation_id::text, 0));
  select * into operation from atum.desktop_messaging_operations candidate
  where candidate.actor_user_id = desktop_mark_read.actor_user_id
    and candidate.operation_id = requested_operation_id;
  if found then
    if operation.operation_kind <> 'mark_read' or operation.request_fingerprint <> normalized_request_fingerprint
    then raise exception 'idempotency_conflict' using errcode = '23505'; end if;
    return operation.result || jsonb_build_object('replayed', true);
  end if;
  select * into participant from atum.conversation_participants candidate
  where candidate.conversation_id = target_conversation_id and candidate.user_id = actor_user_id for update;
  if participant.id is null or not atum.desktop_is_conversation_member(actor_user_id, target_conversation_id)
  then raise exception 'forbidden' using errcode = '42501'; end if;
  select * into target_message from atum.messages candidate
  where candidate.id = through_message_id and candidate.conversation_id = target_conversation_id;
  if target_message.id is null then raise exception 'invalid_request' using errcode = '22023'; end if;
  if participant.last_read_message_id is not null then
    select * into current_message from atum.messages where id = participant.last_read_message_id;
  end if;
  if current_message.id is null or (target_message.created_at, target_message.id) > (current_message.created_at, current_message.id) then
    update atum.conversation_participants set last_read_message_id = target_message.id, read_at = now()
    where id = participant.id returning * into participant;
    perform atum.desktop_append_messaging_change(target_conversation_id, 'read_state', 'upsert', actor_user_id::text,
      jsonb_build_object('last_read_message_id', participant.last_read_message_id, 'read_at', participant.read_at));
  end if;
  result := jsonb_build_object('read_state', jsonb_build_object(
    'conversation_id', target_conversation_id,
    'last_read_message_id', participant.last_read_message_id,
    'read_at', participant.read_at
  ), 'replayed', false);
  insert into atum.desktop_messaging_operations values (
    actor_user_id, requested_operation_id, 'mark_read', normalized_request_fingerprint, result, now()
  );
  return result;
end;
$$;

create or replace function atum.desktop_set_conversation_state(
  actor_user_id uuid,
  target_conversation_id uuid,
  archived boolean,
  muted boolean,
  pinned boolean,
  requested_operation_id uuid,
  normalized_request_fingerprint text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  operation atum.desktop_messaging_operations%rowtype;
  state atum.conversation_personal_state%rowtype;
  result jsonb;
begin
  perform atum.lock_group_conversation(target_conversation_id);
  if atum.is_group_conversation(target_conversation_id) and not atum.desktop_is_conversation_member(actor_user_id,target_conversation_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('desktop-operation:' || actor_user_id::text || ':' || requested_operation_id::text, 0));
  select * into operation from atum.desktop_messaging_operations candidate
  where candidate.actor_user_id = desktop_set_conversation_state.actor_user_id
    and candidate.operation_id = requested_operation_id;
  if found then
    if operation.operation_kind <> 'conversation_state' or operation.request_fingerprint <> normalized_request_fingerprint
    then raise exception 'idempotency_conflict' using errcode = '23505'; end if;
    return operation.result || jsonb_build_object('replayed', true);
  end if;
  if not atum.desktop_is_conversation_member(actor_user_id, target_conversation_id) then
    raise exception 'forbidden' using errcode = '42501'; end if;
  insert into atum.conversation_personal_state (
    conversation_id, user_id, archived_at, muted_at, pinned_at, updated_at
  ) values (
    target_conversation_id, actor_user_id,
    case when archived then now() else null end,
    case when muted then now() else null end,
    case when pinned then now() else null end, now()
  ) on conflict (conversation_id, user_id) do update set
    archived_at = excluded.archived_at, muted_at = excluded.muted_at,
    pinned_at = excluded.pinned_at, updated_at = now()
  returning * into state;
  perform atum.desktop_append_messaging_change(target_conversation_id, 'participant', 'upsert', actor_user_id::text,
    jsonb_build_object('archived', state.archived_at is not null, 'muted', state.muted_at is not null, 'pinned', state.pinned_at is not null));
  result := jsonb_build_object('conversation_state', jsonb_build_object(
    'conversation_id', target_conversation_id, 'archived', state.archived_at is not null,
    'muted', state.muted_at is not null, 'pinned', state.pinned_at is not null,
    'updated_at', state.updated_at
  ), 'replayed', false);
  insert into atum.desktop_messaging_operations values (
    actor_user_id, requested_operation_id, 'conversation_state', normalized_request_fingerprint, result, now()
  );
  return result;
end;
$$;

create or replace function atum.desktop_forward_message(
  actor_user_id uuid,
  source_message_id uuid,
  target_conversation_id uuid,
  requested_client_message_id uuid,
  normalized_request_fingerprint text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  source atum.messages%rowtype;
  existing atum.messages%rowtype;
  created atum.messages%rowtype;
begin
  if atum.is_group_conversation(target_conversation_id) or exists (
    select 1 from atum.messages m where m.id = source_message_id and atum.is_group_conversation(m.conversation_id)) then
    raise exception 'group_forward_unavailable' using errcode = '55000';
  end if;
  if not atum.desktop_is_conversation_member(actor_user_id, target_conversation_id) then
    raise exception 'forbidden' using errcode = '42501'; end if;
  select * into source from atum.messages candidate where candidate.id = source_message_id;
  if source.id is null then raise exception 'not_found' using errcode = 'P0002'; end if;
  if source.recalled_at is not null or source.conversation_id = target_conversation_id then
    raise exception 'feature_unavailable' using errcode = 'P0001'; end if;
  if not atum.desktop_is_conversation_member(actor_user_id, source.conversation_id) then
    raise exception 'forbidden' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(hashtextextended(
    'desktop-message:' || actor_user_id::text || ':' || target_conversation_id::text || ':' || requested_client_message_id::text, 0
  ));
  select * into existing from atum.messages message
  where message.conversation_id = target_conversation_id
    and message.sender_type = 'user' and message.sender_id = actor_user_id::text
    and message.client_message_id = requested_client_message_id;
  if found then
    if existing.request_fingerprint is distinct from normalized_request_fingerprint
      or existing.forwarded_from_message_id is distinct from source_message_id
    then raise exception 'idempotency_conflict' using errcode = '23505'; end if;
    return jsonb_build_object('message', atum.desktop_message_json(existing.id), 'replayed', true);
  end if;
  insert into atum.messages (
    conversation_id, sender_type, sender_id, content, metadata,
    forwarded_from_message_id, client_message_id, request_fingerprint
  ) values (
    target_conversation_id, 'user', actor_user_id::text, source.content,
    jsonb_build_object('locale', coalesce(source.metadata ->> 'locale', 'vi'),
      'client_message_id', requested_client_message_id),
    source_message_id, requested_client_message_id, normalized_request_fingerprint
  ) returning * into created;
  return jsonb_build_object('message', atum.desktop_message_json(created.id), 'replayed', false);
end;
$$;

create or replace function atum.enforce_message_safety()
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
  if atum.is_group_conversation(new.conversation_id) then
    perform atum.lock_group_conversation(new.conversation_id);
    if tg_op = 'INSERT' then
      if new.sender_type <> 'user' then raise exception 'group_target_delivery_unavailable' using errcode = '55000'; end if;
      perform atum.group_assert_writable(new.sender_id::uuid,new.conversation_id);
      if new.forwarded_from_message_id is not null or new.kind <> 'text' or new.payload is not null then
        raise exception 'group_media_unavailable' using errcode = '55000';
      end if;
    end if;
    return new; -- blocks gate admission, never interaction between room members
  end if;
  if new.forwarded_from_message_id is not null and exists (select 1 from atum.messages m
    where m.id = new.forwarded_from_message_id and atum.is_group_conversation(m.conversation_id)) then
    raise exception 'group_forward_unavailable' using errcode = '55000';
  end if;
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

create or replace function atum.enqueue_mention_message_for(
  caller uuid,
  target_message_id uuid,
  target_conversation_id uuid,
  target_content text,
  target_locale text,
  target_mentioned_agent text,
  target_owner_user_id uuid,
  target_revision integer,
  target_start_offset integer,
  target_end_offset integer,
  target_reply_to_message_id uuid default null
) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  app_row atum.apps%rowtype;
  existing atum.messages%rowtype;
  job_id uuid := gen_random_uuid();
  owner_assistant_name text;
  mention_token text;
  source_version integer;
begin
  perform atum.lock_group_conversation(target_conversation_id);
  if atum.is_group_conversation(target_conversation_id) then
    raise exception 'group_target_delivery_unavailable' using errcode = '55000';
  end if;
  if caller is null then raise exception 'authentication_required' using errcode='42501'; end if;
  if target_mentioned_agent <> 'binh-minh' or target_revision < 0
    or target_locale not in ('vi','en') or length(btrim(target_content)) not between 1 and 50000
    or target_start_offset < 0 or target_end_offset <= target_start_offset then
    raise exception 'invalid_mention' using errcode='22023';
  end if;
  if not exists(select 1 from atum.conversation_participants p where p.conversation_id=target_conversation_id
    and p.participant_type='user' and p.user_id=caller) then
    raise exception 'not_conversation_participant' using errcode='42501';
  end if;
  if not exists(select 1 from atum.conversation_participants p where p.conversation_id=target_conversation_id
    and p.participant_type='user' and p.user_id=target_owner_user_id) then
    raise exception 'mention_owner_not_participant' using errcode='42501';
  end if;
  select h.assistant_name into owner_assistant_name from atum.handles h where h.user_id=target_owner_user_id;
  -- The span is a Unicode-code-point token. It must be a complete custom
  -- assistant name (with or without @) or the universal Trợ lý fallback, with
  -- the same boundary grammar the client uses. This keeps desktop's opaque
  -- span honest without a second name parser in the desktop route.
  if target_end_offset > char_length(btrim(target_content))
    or (target_start_offset > 0 and substring(btrim(target_content) from target_start_offset for 1) !~ '[[:space:],.;:!?()]')
    or (target_end_offset < char_length(btrim(target_content)) and substring(btrim(target_content) from target_end_offset + 1 for 1) !~ '[[:space:],.;:!?()]') then
    raise exception 'invalid_mention' using errcode='22023';
  end if;
  mention_token := substring(btrim(target_content) from target_start_offset + 1 for target_end_offset - target_start_offset);
  if not (
    lower(mention_token) in (lower('Trợ lý'), lower('@Trợ lý'))
    -- Desktop presents a stable product label rather than exposing each
    -- account's configurable assistant name. It may address only the caller's
    -- own assistant, so browser participant-name routing remains unambiguous.
    or (target_owner_user_id = caller and lower(mention_token) in ('atum', '@atum'))
    or (owner_assistant_name is not null and lower(mention_token) in (lower(owner_assistant_name), lower('@' || owner_assistant_name)))
  ) then raise exception 'invalid_mention' using errcode='22023'; end if;
  -- Same-conversation reply scope, matching `atum.desktop_send_message` and
  -- the web mention path.
  if target_reply_to_message_id is not null and not exists(
    select 1 from atum.messages m where m.id=target_reply_to_message_id
      and m.conversation_id=target_conversation_id) then
    raise exception 'invalid_mention' using errcode='22023';
  end if;
  select * into existing from atum.messages m where m.id=target_message_id;
  if existing.id is not null then
    if existing.sender_type <> 'user' or existing.sender_id <> caller::text
      or existing.conversation_id <> target_conversation_id or existing.content <> btrim(target_content) then
      raise exception 'message_idempotency_conflict' using errcode='23505';
    end if;
    return jsonb_build_object('message_id',existing.id,'job_id',(select j.id from atum.specialist_turn_jobs j
      where j.source_message_id=existing.id and j.mention_agent=target_mentioned_agent and j.mention_revision=target_revision),'created',false);
  end if;
  select * into app_row from atum.apps a where a.slug='troly' and a.status='active' for share;
  if app_row.id is null then raise exception 'assistant_unavailable' using errcode='55000'; end if;
  -- Explicit sender_type is the loop fence: assistant/specialist output cannot enter this RPC.
  insert into atum.messages(id,conversation_id,sender_type,sender_id,content,metadata,reply_to_message_id)
    values(target_message_id,target_conversation_id,'user',caller::text,btrim(target_content),
      jsonb_build_object('client_message_id',target_message_id,'locale',target_locale,'mention_dispatch',
        jsonb_build_object('job_id',job_id,'agent',target_mentioned_agent,'revision',target_revision,'state','pending')),
      target_reply_to_message_id);
  select m.version into source_version from atum.messages m where m.id=target_message_id;
  insert into atum.message_mentions(message_id,conversation_id,mentioned_agent,owner_user_id,revision,start_offset,end_offset,source_version,mention_token)
    values(target_message_id,target_conversation_id,target_mentioned_agent,target_owner_user_id,target_revision,target_start_offset,target_end_offset,source_version,mention_token)
    on conflict(message_id,mentioned_agent,revision) do nothing;
  insert into atum.specialist_turn_jobs(id,source_message_id,conversation_id,user_id,app_id,specialist,
    invocation_app_version_id,mention_agent,mention_owner_user_id,mention_revision)
    values(job_id,target_message_id,target_conversation_id,caller,app_row.id,'troly',case when exists(
      select 1 from atum.app_versions v where v.id=app_row.active_version_id and v.app_id=app_row.id
        and v.status='approved' and v.conformance_status='passed') then app_row.active_version_id else null end,
      target_mentioned_agent,target_owner_user_id,target_revision)
    on conflict(source_message_id,mention_agent,mention_revision) where mention_agent is not null do nothing;
  return jsonb_build_object('message_id',target_message_id,'job_id',job_id,'created',true);
end; $$;

create or replace function atum.claim_mention_turn_jobs(target_user_id uuid, batch_size integer default 3, lease_seconds integer default 150)
returns setof atum.specialist_turn_jobs language plpgsql security definer set search_path = '' as $$
begin
  -- Acquire room locks before the bulk job updates below.
  perform atum.lock_group_conversation(c.id) from atum.conversations c
    where c.kind = 'group' and exists(select 1 from atum.specialist_turn_jobs j
      where j.conversation_id=c.id and j.user_id=target_user_id and j.status in ('pending','processing')) order by c.id;
  update atum.specialist_turn_jobs j set status='failed',last_error_code='lease_expired',dead_lettered_at=now(),
    lease_token=null,lease_expires_at=null,updated_at=now()
  where j.mention_agent is not null and j.user_id=target_user_id and j.status='processing'
    and j.lease_expires_at<now() and j.attempts>=j.max_attempts;

  -- Preserve 0071's machine-readable membership failure. Source edits,
  -- recalls and blocks revoke this particular mention, while participant
  -- removal revokes the conversation membership that authorized it.
  with invalid_membership as (
    update atum.specialist_turn_jobs j set status='failed',last_error_code='membership_revoked',dead_lettered_at=now(),
      lease_token=null,lease_expires_at=null,updated_at=now()
    where j.mention_agent is not null and j.user_id=target_user_id and j.status in ('pending','processing') and (
      not exists(select 1 from atum.conversation_participants p where p.conversation_id=j.conversation_id
        and p.participant_type='user' and p.user_id=j.user_id and p.left_at is null)
      or not exists(select 1 from atum.conversation_participants p where p.conversation_id=j.conversation_id
        and p.participant_type='user' and p.user_id=j.mention_owner_user_id and p.left_at is null)
    ) returning j.source_message_id
  ) update atum.messages m set metadata=jsonb_set(m.metadata,'{mention_dispatch}',
    (m.metadata->'mention_dispatch')||jsonb_build_object('state','dead_lettered','error_code','membership_revoked'),true)
  from invalid_membership where m.id=invalid_membership.source_message_id;

  with invalid_mention as (
    update atum.specialist_turn_jobs j set status='failed',last_error_code='mention_revoked',dead_lettered_at=now(),
      lease_token=null,lease_expires_at=null,updated_at=now()
    where j.mention_agent is not null and j.user_id=target_user_id and j.status in ('pending','processing') and (
      atum.is_group_conversation(j.conversation_id) or atum.conversation_has_block(j.conversation_id,j.user_id)
      or not exists(select 1 from atum.messages m join atum.message_mentions mm on mm.message_id=m.id
          and mm.conversation_id=j.conversation_id and mm.mentioned_agent=j.mention_agent
          and mm.owner_user_id=j.mention_owner_user_id and mm.revision=j.mention_revision
        where m.id=j.source_message_id and m.recalled_at is null and m.version=mm.source_version
          and substring(m.content from mm.start_offset + 1 for mm.end_offset-mm.start_offset)=mm.mention_token)
    ) returning j.source_message_id
  ) update atum.messages m set metadata=jsonb_set(m.metadata,'{mention_dispatch}',
    (m.metadata->'mention_dispatch')||jsonb_build_object('state','dead_lettered','error_code','mention_revoked'),true)
  from invalid_mention where m.id=invalid_mention.source_message_id;

  return query with candidates as materialized (
    select j.id from atum.specialist_turn_jobs j
    where j.mention_agent is not null and j.user_id=target_user_id and ((j.status='pending' and j.next_attempt_at<=now())
      or (j.status='processing' and j.lease_expires_at<now() and j.attempts<j.max_attempts))
    order by j.next_attempt_at,j.created_at for update skip locked limit greatest(1,least(batch_size,1))
  ) update atum.specialist_turn_jobs j set status='processing',attempts=j.attempts+1,
    lease_token=gen_random_uuid(),lease_expires_at=now()+make_interval(secs=>greatest(30,least(lease_seconds,300))),
    updated_at=now(),last_error_code=null from candidates where j.id=candidates.id returning j.*;
end; $$;

create or replace function atum.persist_mention_turn_reply(target_job_id uuid,target_lease_token uuid,target_reply_id uuid,reply_text text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  j atum.specialist_turn_jobs%rowtype;
  reply_id uuid;
  source_recalled timestamptz;
  source_content text;
  source_version integer;
  mention_start integer;
  mention_end integer;
  mention_token text;
  reply_target uuid;
begin
  perform atum.lock_group_conversation((select x.conversation_id from atum.specialist_turn_jobs x where x.id=target_job_id));
  if exists(select 1 from atum.specialist_turn_jobs x where x.id=target_job_id and atum.is_group_conversation(x.conversation_id)) then return null; end if;
  select * into j from atum.specialist_turn_jobs where id=target_job_id for update;
  if j.id is null or j.mention_agent is null then return null; end if;
  select id into reply_id from atum.messages where metadata->>'mention_job_id'=j.id::text;
  if reply_id is not null then
    if j.status <> 'completed' then update atum.specialist_turn_jobs set status='completed',terminal_reply_id=reply_id,
      lease_token=null,lease_expires_at=null,completed_at=now(),updated_at=now() where id=j.id; end if;
    return jsonb_build_object('state','completed','reply_id',reply_id,'deduplicated',true);
  end if;
  if j.status<>'processing' or j.lease_token<>target_lease_token or j.lease_expires_at<=now() then return null; end if;
  select m.recalled_at,m.content,m.version,mm.start_offset,mm.end_offset,mm.mention_token,m.reply_to_message_id
    into source_recalled,source_content,source_version,mention_start,mention_end,mention_token,reply_target
    from atum.messages m join atum.message_mentions mm on mm.message_id=m.id
      and mm.conversation_id=j.conversation_id and mm.mentioned_agent=j.mention_agent
      and mm.owner_user_id=j.mention_owner_user_id and mm.revision=j.mention_revision
    where m.id=j.source_message_id;
  if not exists(select 1 from atum.conversation_participants p where p.conversation_id=j.conversation_id
      and p.participant_type='user' and p.user_id=j.user_id and p.left_at is null)
    or not exists(select 1 from atum.conversation_participants p where p.conversation_id=j.conversation_id
      and p.participant_type='user' and p.user_id=j.mention_owner_user_id and p.left_at is null) then
    perform atum.dead_letter_mention_turn_job(j.id,j.lease_token,'membership_revoked');
    return jsonb_build_object('state','dead_lettered','error_code','membership_revoked');
  end if;
  if source_content is null or source_recalled is not null or source_version is distinct from (
      select mm.source_version from atum.message_mentions mm where mm.message_id=j.source_message_id
        and mm.conversation_id=j.conversation_id and mm.mentioned_agent=j.mention_agent
        and mm.owner_user_id=j.mention_owner_user_id and mm.revision=j.mention_revision)
    or substring(source_content from mention_start + 1 for mention_end-mention_start) is distinct from mention_token
    or atum.conversation_has_block(j.conversation_id,j.user_id)
    or (reply_target is not null and not exists(select 1 from atum.messages r where r.id=reply_target and r.conversation_id=j.conversation_id)) then
    perform atum.dead_letter_mention_turn_job(j.id,j.lease_token,'mention_revoked');
    return jsonb_build_object('state','dead_lettered','error_code','mention_revoked');
  end if;
  insert into atum.messages(id,conversation_id,sender_type,sender_id,content,metadata,reply_to_message_id)
    values(target_reply_id,j.conversation_id,'specialist','troly',reply_text,
      jsonb_build_object('mention_job_id',j.id,'mention_message_id',j.source_message_id,'assistant_of',j.mention_owner_user_id,
        'turn_id',j.source_message_id,'dispatch_job_id',j.id),j.source_message_id)
    on conflict do nothing returning id into reply_id;
  if reply_id is null then select id into reply_id from atum.messages where metadata->>'mention_job_id'=j.id::text; end if;
  update atum.specialist_turn_jobs set status='completed',terminal_reply_id=reply_id,lease_token=null,lease_expires_at=null,
    completed_at=now(),updated_at=now(),last_error_code=null where id=j.id;
  update atum.messages set metadata=jsonb_set(metadata,'{mention_dispatch}',
    (metadata->'mention_dispatch')||jsonb_build_object('state','completed','reply_id',reply_id),true) where id=j.source_message_id;
  return jsonb_build_object('state','completed','reply_id',reply_id,'deduplicated',false);
end; $$;

create or replace function atum.fail_mention_turn_job(
  target_job_id uuid,
  target_lease_token uuid,
  error_code text,
  retryable boolean default true
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  source_id uuid;
  next_status text;
  normalized text := left(coalesce(nullif(error_code, ''), 'turn_failed'), 100);
begin
  perform atum.lock_group_conversation((select x.conversation_id from atum.specialist_turn_jobs x where x.id=target_job_id));
  if exists(select 1 from atum.specialist_turn_jobs x where x.id=target_job_id and atum.is_group_conversation(x.conversation_id)) then return false; end if;
  update atum.specialist_turn_jobs job
  set status = case when retryable and job.attempts < job.max_attempts then 'pending' else 'failed' end,
      next_attempt_at = case when retryable and job.attempts < job.max_attempts
        then now() + make_interval(secs => 15 * job.attempts * job.attempts)
        else job.next_attempt_at end,
      dead_lettered_at = case when retryable and job.attempts < job.max_attempts then null else now() end,
      lease_token = null, lease_expires_at = null, updated_at = now(),
      last_error_code = normalized
  where job.id = target_job_id and job.mention_agent is not null
    and job.status = 'processing' and job.lease_token = target_lease_token
  returning job.source_message_id, job.status into source_id, next_status;
  if source_id is null then return false; end if;

  update atum.messages message
  set metadata = jsonb_set(
    message.metadata,
    '{mention_dispatch}',
    (message.metadata -> 'mention_dispatch') || jsonb_build_object(
      -- `failed` is not in the client vocabulary; a terminal mention failure is
      -- surfaced as dead_lettered, which the transcript already renders.
      'state', case when next_status = 'pending' then 'pending' else 'dead_lettered' end,
      'error_code', normalized
    ),
    true
  ) where message.id = source_id;
  return true;
end;
$$;

create or replace function atum.dead_letter_mention_turn_job(target_job_id uuid,target_lease_token uuid,error_code text)
returns boolean language plpgsql security definer set search_path='' as $$
declare source_id uuid;
begin
  perform atum.lock_group_conversation((select x.conversation_id from atum.specialist_turn_jobs x where x.id=target_job_id));
  if exists(select 1 from atum.specialist_turn_jobs x where x.id=target_job_id and atum.is_group_conversation(x.conversation_id)) then return false; end if;
  update atum.specialist_turn_jobs j set status='failed',lease_token=null,lease_expires_at=null,
    last_error_code=left(error_code,100),dead_lettered_at=now(),updated_at=now()
  where j.id=target_job_id and j.mention_agent is not null and j.status='processing' and j.lease_token=target_lease_token
  returning j.source_message_id into source_id;
  if source_id is null then return false; end if;
  update atum.messages set metadata=jsonb_set(metadata,'{mention_dispatch}',
    (metadata->'mention_dispatch')||jsonb_build_object('state','dead_lettered','error_code',left(error_code,100)),true)
  where id=source_id;
  return true;
end;
$$;

create or replace function atum.replay_dead_lettered_mention_job(target_job_id uuid)
returns boolean language plpgsql security definer set search_path='' as $$
declare source_id uuid;
begin
  perform atum.lock_group_conversation((select x.conversation_id from atum.specialist_turn_jobs x where x.id=target_job_id));
  if exists(select 1 from atum.specialist_turn_jobs x where x.id=target_job_id and atum.is_group_conversation(x.conversation_id)) then return false; end if;
  update atum.specialist_turn_jobs j set status='pending',attempts=0,next_attempt_at=now(),lease_token=null,
    lease_expires_at=null,last_error_code=null,dead_lettered_at=null,retry_generation=j.retry_generation+1,
    operator_replay_count=j.operator_replay_count+1,updated_at=now()
  where j.id=target_job_id and j.mention_agent is not null and j.status='failed'
    and j.operator_replay_count<100 and j.terminal_reply_id is null returning j.source_message_id into source_id;
  if source_id is null then return false; end if;
  update atum.messages set metadata=jsonb_set(metadata,'{mention_dispatch}',
    ((metadata->'mention_dispatch')-'error_code')||jsonb_build_object('state','pending'),true) where id=source_id;
  return true;
end;
$$;

create or replace function atum.heartbeat_mention_turn_job(target_job_id uuid,target_lease_token uuid,lease_seconds integer default 150)
returns boolean language sql security definer set search_path='' as $$
  update atum.specialist_turn_jobs j set lease_expires_at=now()+make_interval(secs=>greatest(30,least(lease_seconds,300))),updated_at=now()
  where j.id=target_job_id and j.mention_agent is not null and j.status='processing'
    and not atum.is_group_conversation(j.conversation_id)
    and j.lease_token=target_lease_token and j.lease_expires_at>now() returning true;
$$;

create function atum.group_revoke_legacy_jobs()
returns trigger language plpgsql security definer set search_path = '' as $$
declare room_id uuid;
begin
  if tg_table_name = 'conversations' then
    room_id := new.id;
    if new.retired_at is not distinct from old.retired_at then return null; end if;
  else
    room_id := coalesce(new.conversation_id,old.conversation_id);
    if tg_op = 'UPDATE' and new.left_at is not distinct from old.left_at then return null; end if;
  end if;
  if not atum.is_group_conversation(room_id) then return null; end if;
  -- The lifecycle RPC already owns this room lock before changing membership.
  perform atum.lock_group_conversation(room_id);
  update atum.specialist_turn_jobs j set status='failed',last_error_code='membership_revoked',
    dead_lettered_at=now(),lease_token=null,lease_expires_at=null,updated_at=now()
    where j.conversation_id=room_id and j.status in ('pending','processing');
  return null;
end; $$;
revoke all on function atum.group_revoke_legacy_jobs() from public,anon,authenticated,service_role;
create trigger group_departure_revoke_jobs after update or delete on atum.conversation_participants
  for each row execute function atum.group_revoke_legacy_jobs();
create trigger group_retirement_revoke_jobs after update of retired_at on atum.conversations
  for each row execute function atum.group_revoke_legacy_jobs();



create or replace function atum.social_direct_thread_id(left_user_id uuid, right_user_id uuid)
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
    and conversation.mode = 'normal' and conversation.kind = 'direct'
    and not exists (
      select 1
      from atum.conversation_participants extra
      where extra.conversation_id = mine.conversation_id
        and extra.id not in (mine.id, peer.id)
    )
  order by mine.conversation_id
  limit 1;
$$;

create or replace function atum.resolve_desktop_artifact_ref(
  target_user_id uuid,
  target_conversation_id uuid,
  target_resource_id text,
  target_revision text default null
)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  with authorized_specialist as (
    select pg_catalog.min(participant.specialist) as specialist
    from atum.conversation_participants participant
    where participant.conversation_id = target_conversation_id and participant.left_at is null
      and not atum.is_group_conversation(target_conversation_id)
      and atum.desktop_is_conversation_member(target_user_id,target_conversation_id)
      and (
        (participant.participant_type = 'user' and participant.user_id = target_user_id)
        or participant.participant_type = 'specialist'
      )
    having pg_catalog.count(*) filter (
      where participant.participant_type = 'user' and participant.user_id = target_user_id
    ) = 1
      and pg_catalog.count(*) filter (where participant.participant_type = 'specialist') = 1
  ), matched as (
    select authority.specialist, reference.value as resource_ref
    from authorized_specialist authority
    join atum.messages message
      on message.conversation_id = target_conversation_id
      and message.sender_type = 'specialist'
      and message.sender_id = authority.specialist
    cross join lateral pg_catalog.jsonb_array_elements(
      coalesce(atum.desktop_resource_refs_json(message.metadata -> 'resource_refs'), '[]'::jsonb)
    ) reference(value)
    where target_revision is null
      and reference.value ->> 'resource_id' = target_resource_id
    order by message.created_at desc, message.id desc
    limit 1
  )
  select pg_catalog.jsonb_build_object(
    'specialist', matched.specialist,
    'resource_ref', matched.resource_ref
  )
  from matched;
$$;

create or replace function atum.app_memory_subject_is_bound(
  target_app_id uuid,
  target_user_id uuid
)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select target_app_id is not null
    and target_user_id is not null
    and exists (
      select 1
      from atum.apps app
      join atum.conversation_participants app_participant
        on app_participant.participant_type = 'specialist'
        and app_participant.specialist = app.slug
      join atum.conversation_participants subject_participant
        on subject_participant.conversation_id = app_participant.conversation_id
        and subject_participant.participant_type = 'user'
        and subject_participant.user_id = target_user_id
      where app.id = target_app_id
        and app_participant.left_at is null and subject_participant.left_at is null
        and not atum.is_group_conversation(app_participant.conversation_id)
        and app.status = 'active'
    )
    and atum.app_subject_relationship_is_authorized(target_app_id, target_user_id);
$$;

create or replace function atum.app_subject_relationship_is_authorized(
  target_app_id uuid,
  target_user_id uuid
)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select target_app_id is not null
    and target_user_id is not null
    and exists (
      select 1
      from atum.apps app
      where app.id = target_app_id
        and app.status = 'active'
        and (
          -- (i) The user opened the conversation themselves: a conversation
          -- between this subject and this app that the app did not mint.
          exists (
            select 1
            from atum.conversations conversation
            left join atum.conversation_origins origin
              on origin.conversation_id = conversation.id
            where conversation.user_id = target_user_id
              and conversation.specialist = app.slug
              and coalesce(origin.origin, 'user') = 'user'
          )
          -- (ii) The user actually spoke to the app. This is what makes an
          -- app-origin bootstrap thread become a real relationship: the moment
          -- the subject replies in it, the app is bound.
          or exists (
            select 1
            from atum.conversation_participants app_participant
            join atum.conversation_participants subject_participant
              on subject_participant.conversation_id = app_participant.conversation_id
              and subject_participant.participant_type = 'user'
              and subject_participant.user_id = target_user_id
            join atum.messages message
              on message.conversation_id = app_participant.conversation_id
              and message.sender_type = 'user'
              and message.sender_id = target_user_id::text
            where app_participant.participant_type = 'specialist'
              and app_participant.left_at is null and subject_participant.left_at is null
              and not atum.is_group_conversation(app_participant.conversation_id)
              and app_participant.specialist = app.slug
          )
          -- (iii) The user declared interest in the app from the shell.
          or exists (
            select 1 from atum.specialist_interest interest
            where interest.user_id = target_user_id
              and interest.specialist = app.slug
          )
          -- (iv) The user installed the app. Canonically the right concept and
          -- the intended long-term signal; dormant today by design (0027/0028),
          -- so it is included but never the only disjunct.
          or exists (
            select 1 from atum.app_installations installation
            where installation.app_id = app.id
              and installation.user_id = target_user_id
              and installation.status = 'active'
          )
          -- (v) The user accepted an introduction to this app. Keeps
          -- `atum.decide_introduction` working without rewriting it.
          or exists (
            select 1 from atum.introductions introduction
            where introduction.user_id = target_user_id
              and introduction.to_app_id = app.id
              and introduction.status = 'accepted'
          )
        )
    );
$$;

create or replace function atum.claim_specialist_turn_job(target_message_id uuid, target_specialist text, lease_seconds integer default 150)
returns setof atum.specialist_turn_jobs
language sql
security definer
set search_path = ''
as $$
  with candidate as materialized (
    select job.id
    from atum.specialist_turn_jobs job
    where not atum.is_group_conversation(job.conversation_id) and job.source_message_id = target_message_id
      and job.specialist = lower(target_specialist)
      and job.status = 'pending'
      and job.next_attempt_at <= now()
    for update skip locked
  ), claimed as materialized (
    update atum.specialist_turn_jobs job
    set status = 'processing',
        attempts = job.attempts + 1,
        lease_token = gen_random_uuid(),
        lease_expires_at = now() + make_interval(secs => greatest(30, least(lease_seconds, 300))),
        updated_at = now(),
        last_error_code = null
    from candidate
    where job.id = candidate.id
    returning job.*
  ), marked as (
    update atum.messages message
    set metadata = jsonb_set(
      message.metadata,
      '{specialist_dispatch}',
      (message.metadata -> 'specialist_dispatch') || jsonb_build_object('state', 'processing', 'attempt', claimed.attempts),
      true
    )
    from claimed
    where message.id = claimed.source_message_id
    returning message.id
  )
  select claimed.* from claimed;
$$;

create or replace function atum.claim_specialist_turn_jobs(batch_size integer default 3, lease_seconds integer default 150)
returns setof atum.specialist_turn_jobs language sql security definer set search_path='' as $$
  with exhausted as materialized (
    update atum.specialist_turn_jobs job set status='failed',lease_token=null,lease_expires_at=null,
      updated_at=now(),last_error_code='lease_expired'
    where not atum.is_group_conversation(job.conversation_id) and job.mention_agent is null and job.status='processing' and job.lease_expires_at<now()
      and job.attempts>=job.max_attempts returning job.source_message_id,job.attempts
  ), exhausted_marked as (
    update atum.messages message set metadata=jsonb_set(message.metadata,'{specialist_dispatch}',
      (message.metadata->'specialist_dispatch')||jsonb_build_object('state','failed','attempt',exhausted.attempts,'error_code','lease_expired'),true)
    from exhausted where message.id=exhausted.source_message_id returning message.id
  ), candidates as materialized (
    select job.id from atum.specialist_turn_jobs job where not atum.is_group_conversation(job.conversation_id) and job.mention_agent is null and (
      (job.status='pending' and job.next_attempt_at<=now()) or
      (job.status='processing' and job.lease_expires_at<now() and job.attempts<job.max_attempts))
    order by job.next_attempt_at,job.created_at for update skip locked limit greatest(1,least(batch_size,10))
  ), claimed as materialized (
    update atum.specialist_turn_jobs job set status='processing',attempts=job.attempts+1,
      lease_token=gen_random_uuid(),lease_expires_at=now()+make_interval(secs=>greatest(30,least(lease_seconds,300))),
      updated_at=now(),last_error_code=null from candidates where job.id=candidates.id returning job.*
  ), marked as (
    update atum.messages message set metadata=jsonb_set(message.metadata,'{specialist_dispatch}',
      (message.metadata->'specialist_dispatch')||jsonb_build_object('state','processing','attempt',claimed.attempts),true)
    from claimed where message.id=claimed.source_message_id returning message.id
  ) select claimed.* from claimed;
$$;

create or replace function atum.specialist_turn_job_is_current(target_job_id uuid, target_lease_token uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from atum.specialist_turn_jobs job
    where not atum.is_group_conversation(job.conversation_id) and job.id = target_job_id
      and job.status = 'processing'
      and job.lease_token = target_lease_token
      and job.lease_expires_at > now()
  );
$$;

create or replace function atum.persist_specialist_turn_reply_v1(
  target_job_id uuid,
  target_lease_token uuid,
  target_reply_id uuid,
  reply_text text,
  introduction_offer jsonb default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  job atum.specialist_turn_jobs%rowtype;
  invocation_version atum.app_versions%rowtype;
  canonical_reply_id uuid;
  source_is_current boolean;
  user_is_member boolean;
  specialist_is_member boolean;
  cancellation_code text;
  memory_item jsonb;
  packet_id uuid;
  target_app atum.apps%rowtype;
  introduction_id uuid;
  reply_metadata jsonb;
begin
  if exists(select 1 from atum.specialist_turn_jobs x where x.id=target_job_id and atum.is_group_conversation(x.conversation_id)) then return null; end if;
  select * into job from atum.specialist_turn_jobs candidate
  where candidate.id = target_job_id
    and candidate.status = 'processing'
    and candidate.lease_token = target_lease_token
    and candidate.lease_expires_at > now()
  for update;
  if job.id is null then return null; end if;

  select exists (
    select 1 from atum.messages source_message
    where source_message.id = job.source_message_id
      and source_message.conversation_id = job.conversation_id
      and source_message.sender_type = 'user'
      and source_message.sender_id = job.user_id::text
      and source_message.recalled_at is null
  ) into source_is_current;
  select exists (
    select 1 from atum.conversation_participants participant
    where participant.conversation_id = job.conversation_id and participant.left_at is null
      and participant.participant_type = 'user' and participant.user_id = job.user_id
  ) into user_is_member;
  select exists (
    select 1 from atum.conversation_participants participant
    where participant.conversation_id = job.conversation_id and participant.left_at is null
      and participant.participant_type = 'specialist' and participant.specialist = job.specialist
  ) into specialist_is_member;
  if not source_is_current or not user_is_member or not specialist_is_member then
    cancellation_code := 'turn_cancelled';
  end if;

  if cancellation_code is null then
    for memory_item in
      select value
      from jsonb_array_elements(coalesce(job.context_snapshot -> 'memory', '[]'::jsonb))
    loop
      if not exists (
        select 1 from atum.memory_entries memory
        join atum.app_memory_grants grant_entry
          on grant_entry.user_id = memory.user_id
          and grant_entry.app_id = job.app_id
          and grant_entry.category = memory.category
        where memory.id = (memory_item ->> 'entry_id')::uuid
          and memory.user_id = job.user_id
          and grant_entry.revoked_at is null
          and grant_entry.grant_version = (memory_item ->> 'grant_version')::integer
          and (memory.sensitivity = 'normal' or grant_entry.sensitivity_ceiling = 'sensitive')
      ) then
        cancellation_code := 'memory_context_revoked';
        exit;
      end if;
      if exists (
        select 1 from atum.memory_entries memory
        join atum.app_memory_grants grant_entry
          on grant_entry.user_id = memory.user_id
          and grant_entry.app_id = job.app_id
          and grant_entry.category = memory.category
        where memory.id = (memory_item ->> 'entry_id')::uuid
          and memory.user_id = job.user_id
          and grant_entry.grant_version = (memory_item ->> 'grant_version')::integer
          and grant_entry.expires_at is not null
          and grant_entry.expires_at <= now()
      ) then
        cancellation_code := 'memory_grant_expired';
        exit;
      end if;
      if exists (
        select 1 from atum.memory_entries memory
        join atum.app_memory_grants grant_entry
          on grant_entry.user_id = memory.user_id
          and grant_entry.app_id = job.app_id
          and grant_entry.category = memory.category
        where memory.id = (memory_item ->> 'entry_id')::uuid
          and memory.user_id = job.user_id
          and grant_entry.grant_version = (memory_item ->> 'grant_version')::integer
          and not atum.identity_pin_is_live(
            grant_entry.installation_id, grant_entry.subject_id, grant_entry.app_id
          )
      ) then
        cancellation_code := 'identity_pin_not_live';
        exit;
      end if;
    end loop;
  end if;

  packet_id := nullif(job.context_snapshot ->> 'handoff_packet_id', '')::uuid;
  if cancellation_code is null and packet_id is not null and not exists (
    select 1 from atum.specialist_handoff_packets packet
    where packet.id = packet_id and packet.status = 'pending'
      and packet.revoked_at is null
      and packet.claimed_turn_id = job.source_message_id
      and (packet.expires_at is null or packet.expires_at > now())
  ) then
    cancellation_code := 'handoff_revoked';
  end if;
  if cancellation_code is null and packet_id is not null and exists (
    select 1 from atum.specialist_handoff_packets packet
    where packet.id = packet_id and packet.status = 'pending'
      and packet.claimed_turn_id = job.source_message_id
      and (packet.expires_at is null or packet.expires_at > now())
      and not atum.identity_pin_is_live(
        packet.target_installation_id, packet.target_subject_id, packet.target_app_id
      )
  ) then
    cancellation_code := 'identity_pin_not_live';
  end if;

  if cancellation_code is not null then
    update atum.specialist_turn_jobs current_job
    set status = 'failed', lease_token = null, lease_expires_at = null,
        updated_at = now(), last_error_code = cancellation_code
    where current_job.id = job.id;
    update atum.specialist_handoff_packets set claimed_turn_id = null
    where claimed_turn_id = job.source_message_id and status = 'pending';
    update atum.messages source_message set metadata = jsonb_set(
      source_message.metadata,
      '{specialist_dispatch}',
      (source_message.metadata -> 'specialist_dispatch') || jsonb_build_object(
        'state', 'failed', 'attempt', job.attempts, 'error_code', cancellation_code
      ), true
    ) where source_message.id = job.source_message_id;
    return jsonb_build_object('state', 'cancelled', 'reason', cancellation_code);
  end if;

  if introduction_offer is not null then
    if jsonb_typeof(introduction_offer) <> 'object'
      or char_length(trim(coalesce(introduction_offer ->> 'target', ''))) not between 1 and 63
      or char_length(trim(coalesce(introduction_offer ->> 'reason', ''))) not between 1 and 500
      or char_length(trim(coalesce(introduction_offer ->> 'context_summary', ''))) not between 1 and 2000
    then raise exception 'invalid_introduction_offer' using errcode = '22023'; end if;
    select * into target_app from atum.apps app
    where app.slug = lower(introduction_offer ->> 'target')
      and app.status = 'active' and app.id <> job.app_id;
    if target_app.id is null then raise exception 'invalid_introduction_target' using errcode = '22023'; end if;
    insert into atum.introductions (
      user_id, from_specialist, to_specialist, from_app_id, to_app_id,
      source_turn_id, reason, context_summary, requested_categories
    ) values (
      job.user_id, job.specialist, target_app.slug, job.app_id, target_app.id,
      job.source_message_id, trim(introduction_offer ->> 'reason'),
      trim(introduction_offer ->> 'context_summary'),
      coalesce(array(
        select distinct value::atum.memory_category
        from jsonb_array_elements_text(
          coalesce(introduction_offer -> 'requested_categories', '[]'::jsonb)
        ) value
      ), '{}'::atum.memory_category[])
    ) on conflict (source_turn_id, to_app_id) where source_turn_id is not null do nothing
    returning id into introduction_id;
    if introduction_id is null then
      select id into introduction_id from atum.introductions
      where source_turn_id = job.source_message_id and to_app_id = target_app.id;
    end if;
  end if;

  reply_metadata := jsonb_build_object(
    'turn_id', job.source_message_id,
    'dispatch_job_id', job.id
  );
  if job.invocation_app_version_id is not null then
    select * into strict invocation_version
    from atum.app_versions version_entry
    where version_entry.id = job.invocation_app_version_id
      and version_entry.app_id = job.app_id;
    reply_metadata := reply_metadata || jsonb_build_object(
      'invocation', jsonb_build_object(
        'app_version_id', invocation_version.id,
        'version', invocation_version.version,
        'protocol_version', invocation_version.protocol_version,
        'config_digest', invocation_version.config_digest
      )
    );
  end if;
  if introduction_id is not null then
    reply_metadata := reply_metadata || jsonb_build_object('introduction', jsonb_build_object(
      'introduction_id', introduction_id,
      'target', target_app.slug,
      'reason', trim(introduction_offer ->> 'reason'),
      'status', 'offered',
      'requested_categories', coalesce(introduction_offer -> 'requested_categories', '[]'::jsonb)
    ));
  end if;

  insert into atum.messages (
    id, conversation_id, sender_type, sender_id, content, kind, payload,
    metadata, reply_to_message_id
  ) values (
    target_reply_id, job.conversation_id, 'specialist', job.specialist,
    reply_text, 'text', null, reply_metadata, job.source_message_id
  ) on conflict do nothing
  returning id into canonical_reply_id;
  if canonical_reply_id is null then
    select message.id into canonical_reply_id from atum.messages message
    where message.conversation_id = job.conversation_id
      and message.sender_type = 'specialist'
      and message.sender_id = job.specialist
      and message.metadata ->> 'turn_id' = job.source_message_id::text
    limit 1;
  end if;
  if canonical_reply_id is null then raise exception 'specialist_reply_conflict'; end if;

  if introduction_id is not null then
    update atum.introductions
    set offer_message_id = canonical_reply_id
    where id = introduction_id;
  end if;
  if packet_id is not null then
    update atum.specialist_handoff_packets
    set status = 'consumed', consumed_at = now(), consumed_turn_id = job.source_message_id
    where id = packet_id and status = 'pending' and claimed_turn_id = job.source_message_id;
    update atum.introductions introduction
    set first_turn_at = coalesce(introduction.first_turn_at, now())
    where introduction.id = (
      select packet.introduction_id
      from atum.specialist_handoff_packets packet
      where packet.id = packet_id
    );
  end if;
  update atum.specialist_turn_jobs current_job
  set status = 'completed', lease_token = null, lease_expires_at = null,
      completed_at = now(), updated_at = now(), last_error_code = null,
      terminal_reply_id = canonical_reply_id
  where current_job.id = job.id;
  update atum.messages source_message set metadata = jsonb_set(
    source_message.metadata,
    '{specialist_dispatch}',
    (source_message.metadata -> 'specialist_dispatch')
      || jsonb_build_object('state', 'completed'),
    true
  ) where source_message.id = job.source_message_id;
  return jsonb_build_object(
    'state', 'completed',
    'reply_id', canonical_reply_id,
    'introduction_id', introduction_id
  );
end;
$$;

create or replace function atum.persist_specialist_turn_reply(
  target_job_id uuid,
  target_lease_token uuid,
  target_reply_id uuid,
  reply_text text,
  introduction_offer jsonb default null,
  resource_refs jsonb default '[]'::jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  result jsonb;
  canonical_reply_id uuid;
begin
  if exists(select 1 from atum.specialist_turn_jobs x where x.id=target_job_id and atum.is_group_conversation(x.conversation_id)) then return null; end if;
  if resource_refs is null or jsonb_typeof(resource_refs) <> 'array' then
    raise exception 'invalid_resource_refs' using errcode = '22023';
  end if;
  if jsonb_array_length(resource_refs) > 16 then
    raise exception 'too_many_resource_refs' using errcode = '22023';
  end if;
  if exists (
    select 1
    from jsonb_array_elements(resource_refs) reference
    where jsonb_typeof(reference.value) <> 'object'
  ) then
    raise exception 'invalid_resource_ref' using errcode = '22023';
  end if;
  if exists (
    select 1
    from jsonb_array_elements(resource_refs) reference
    where jsonb_typeof(reference.value -> 'kind') is distinct from 'string'
      or jsonb_typeof(reference.value -> 'resource_id') is distinct from 'string'
      or jsonb_typeof(reference.value -> 'type') is distinct from 'string'
      or jsonb_typeof(reference.value -> 'title') is distinct from 'string'
      or jsonb_typeof(reference.value -> 'status') is distinct from 'string'
      or reference.value ->> 'kind' <> 'artifact'
      or char_length(reference.value ->> 'resource_id') not between 1 and 200
      or char_length(reference.value ->> 'type') not between 1 and 100
      or char_length(reference.value ->> 'title') not between 1 and 500
      or reference.value ->> 'status' not in ('generating', 'ready')
      or (select count(*) from jsonb_object_keys(reference.value)) not between 5 and 6
      or exists (
        select 1 from jsonb_object_keys(reference.value) as object_key(name)
        where object_key.name not in ('kind', 'resource_id', 'type', 'title', 'status', 'presentation')
      )
      or (
        reference.value ? 'presentation'
        and (
          jsonb_typeof(reference.value -> 'presentation') is distinct from 'object'
          or jsonb_typeof(reference.value #> '{presentation,intent}') is distinct from 'string'
          or reference.value #>> '{presentation,intent}' <> 'open'
          or (select count(*) from jsonb_object_keys(reference.value -> 'presentation')) <> 1
          or exists (
            select 1
            from jsonb_object_keys(reference.value -> 'presentation') as presentation_key(name)
            where presentation_key.name <> 'intent'
          )
        )
      )
  ) then
    raise exception 'invalid_resource_ref' using errcode = '22023';
  end if;
  if (
    select count(*) <> count(distinct reference.value ->> 'resource_id')
    from jsonb_array_elements(resource_refs) reference
  ) then
    raise exception 'duplicate_resource_ref' using errcode = '22023';
  end if;

  result := atum.persist_specialist_turn_reply_v1(
    target_job_id,
    target_lease_token,
    target_reply_id,
    reply_text,
    introduction_offer
  );
  if result is null or result ->> 'state' <> 'completed' then
    return result;
  end if;

  canonical_reply_id := (result ->> 'reply_id')::uuid;
  update atum.messages message
  set metadata = jsonb_set(
    coalesce(message.metadata, '{}'::jsonb),
    '{resource_refs}',
    resource_refs,
    true
  )
  where message.id = canonical_reply_id
    and (
      not (coalesce(message.metadata, '{}'::jsonb) ? 'resource_refs')
      or message.metadata -> 'resource_refs' = resource_refs
    );
  if not found then
    raise exception 'specialist_resource_ref_conflict' using errcode = '23505';
  end if;

  return result;
end;
$$;

create or replace function atum.persist_specialist_turn_reply_with_action(
  target_job_id uuid,
  target_lease_token uuid,
  target_reply_id uuid,
  reply_text text,
  introduction_offer jsonb,
  resource_refs jsonb,
  action_payload jsonb,
  target_request_fingerprint text,
  target_locale text,
  target_bounded_context jsonb,
  target_owner_memory jsonb
)
returns jsonb language plpgsql security definer set search_path='' as $$
declare reply_result jsonb; proposal_result jsonb;
begin
  if exists(select 1 from atum.specialist_turn_jobs x where x.id=target_job_id and atum.is_group_conversation(x.conversation_id)) then return null; end if;
  reply_result:=atum.persist_specialist_turn_reply(
    target_job_id,target_lease_token,target_reply_id,reply_text,introduction_offer,resource_refs
  );
  if reply_result->>'state'<>'completed' then return reply_result; end if;
  proposal_result:=atum.create_action_proposal(
    target_job_id,action_payload,target_request_fingerprint,target_locale,target_bounded_context,target_owner_memory
  );
  return reply_result||jsonb_build_object('action',proposal_result);
end;
$$;

create or replace function atum.complete_specialist_turn_job(target_job_id uuid, target_lease_token uuid)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  source_id uuid;
begin
  if exists(select 1 from atum.specialist_turn_jobs x where x.id=target_job_id and atum.is_group_conversation(x.conversation_id)) then return false; end if;
  update atum.specialist_turn_jobs job
  set status = 'completed', lease_token = null, lease_expires_at = null,
      completed_at = now(), updated_at = now(), last_error_code = null
  where job.id = target_job_id and job.status = 'processing'
    and job.lease_token = target_lease_token and job.lease_expires_at > now()
  returning job.source_message_id into source_id;
  if source_id is null then return false; end if;

  update atum.messages message
  set metadata = jsonb_set(
    message.metadata,
    '{specialist_dispatch}',
    (message.metadata -> 'specialist_dispatch') || jsonb_build_object('state', 'completed'),
    true
  ) where message.id = source_id;
  return true;
end;
$$;

create or replace function atum.fail_specialist_turn_job(
  target_job_id uuid,
  target_lease_token uuid,
  error_code text,
  retryable boolean default true
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  source_id uuid;
  next_state text;
  attempt_count integer;
begin
  if exists(select 1 from atum.specialist_turn_jobs x where x.id=target_job_id and atum.is_group_conversation(x.conversation_id)) then return false; end if;
  update atum.specialist_turn_jobs job
  set status = case when retryable and job.attempts < job.max_attempts then 'pending' else 'failed' end,
      next_attempt_at = case when retryable and job.attempts < job.max_attempts
        then now() + make_interval(secs => 15 * job.attempts * job.attempts)
        else job.next_attempt_at end,
      lease_token = null, lease_expires_at = null, updated_at = now(),
      last_error_code = left(coalesce(nullif(error_code, ''), 'turn_failed'), 100)
  where job.id = target_job_id and job.status = 'processing' and job.lease_token = target_lease_token
  returning job.source_message_id, job.status, job.attempts into source_id, next_state, attempt_count;
  if source_id is null then return false; end if;

  update atum.messages message
  set metadata = jsonb_set(
    message.metadata,
    '{specialist_dispatch}',
    (message.metadata -> 'specialist_dispatch') || jsonb_build_object(
      'state', next_state,
      'attempt', attempt_count,
      'error_code', left(coalesce(nullif(error_code, ''), 'turn_failed'), 100)
    ),
    true
  ) where message.id = source_id;
  return true;
end;
$$;

-- Message paging authorizes and projects inside one transaction. A separate
-- HTTP preflight followed by service-role row reads could cross a departure.
create function atum.desktop_message_page(actor_user_id uuid,target_conversation_id uuid,
  after_created_at timestamptz,after_message_id uuid,requested_limit integer)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare result jsonb;
begin
  if (after_created_at is null) <> (after_message_id is null) then
    raise exception 'invalid_request' using errcode = '22023';
  end if;
  perform atum.lock_group_conversation(target_conversation_id);
  if not atum.desktop_is_conversation_member(actor_user_id,target_conversation_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if requested_limit not between 1 and 501 then raise exception 'invalid_request' using errcode = '22023'; end if;
  select coalesce(jsonb_agg(atum.desktop_message_json(m.id) order by m.created_at desc,m.id desc),'[]'::jsonb)
    into result from (select source.id,source.created_at from atum.messages source
      where source.conversation_id=target_conversation_id
        and (after_created_at is null or (source.created_at,source.id) < (after_created_at,after_message_id))
      order by source.created_at desc,source.id desc limit requested_limit) m;
  return result;
end; $$;
revoke all on function atum.desktop_message_page(uuid,uuid,timestamptz,uuid,integer) from public,anon,authenticated;
grant execute on function atum.desktop_message_page(uuid,uuid,timestamptz,uuid,integer) to service_role;



create or replace function atum.after_message_insert_chat_housekeeping()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  update atum.conversation_participants
  set archived_at = null
  where conversation_id = new.conversation_id
    and left_at is null
    and user_id is not null
    and user_id::text <> new.sender_id
    and archived_at is not null;

  update atum.conversations
  set updated_at = now()
  where id = new.conversation_id;

  return new;
end;
$$;


create or replace function atum.set_conversation_block(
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
  if atum.is_group_conversation(target_conversation_id) then raise exception 'feature_unavailable' using errcode='55000'; end if;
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

create or replace function atum.report_conversation(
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
  if atum.is_group_conversation(target_conversation_id) then raise exception 'feature_unavailable' using errcode='55000'; end if;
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

create or replace function atum.retry_specialist_turn_job(
  target_message_id uuid,
  target_specialist text
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  job_id uuid;
  retry_app_id uuid;
  next_generation integer;
begin
  if exists(select 1 from atum.messages m where m.id=target_message_id and atum.is_group_conversation(m.conversation_id)) then return false; end if;
  select app.id into retry_app_id
  from atum.specialist_turn_jobs job
  join atum.apps app on app.id = job.app_id and app.status = 'active'
  where job.source_message_id = target_message_id
    and job.specialist = lower(target_specialist)
    and job.status = 'failed'
    and job.retry_generation < 100
  for share of app;
  if retry_app_id is null then return false; end if;

  update atum.specialist_turn_jobs job
  set status = 'pending', attempts = 0, next_attempt_at = now(),
      lease_token = null, lease_expires_at = null, last_error_code = null,
      retry_generation = job.retry_generation + 1, updated_at = now()
  where job.source_message_id = target_message_id
    and job.specialist = lower(target_specialist)
    and job.app_id = retry_app_id
    and job.status = 'failed'
    and job.retry_generation < 100
  returning job.id, job.retry_generation into job_id, next_generation;
  if job_id is null then return false; end if;

  update atum.messages message
  set metadata = jsonb_set(
    message.metadata,
    '{specialist_dispatch}',
    (message.metadata -> 'specialist_dispatch') - 'error_code'
      || jsonb_build_object(
        'state', 'pending',
        'attempt', 0,
        'retry_generation', next_generation
      ),
    true
  ) where message.id = target_message_id;
  return true;
end;
$$;
