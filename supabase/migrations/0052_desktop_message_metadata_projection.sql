-- G3 repair: the desktop wire dropped `messages.metadata` entirely, so Andy's
-- content-free memory receipt (`metadata.andy_memory`, written by 0043), the
-- specialist dispatch state (`metadata.specialist_dispatch`, written by 0013
-- and advanced by 0025/0026/0042/0043), and the local resident-session routing
-- outcome (`metadata.agent_session`, written by the web send path) could never
-- reach the Atum desktop client. 0046 is already merged and may have been
-- replayed, so this is a forward replacement rather than an amendment to
-- executable history.
--
-- The projection is server-owned filtering, not a raw dump. `atum.messages`
-- carries server-authored provenance that the desktop client must never see:
-- `specialist_dispatch.job_id` and `.retry_generation` are internal scheduler
-- identifiers, and future writers may add further keys under `metadata` for
-- host-side bookkeeping. Every projected key is therefore named explicitly, at
-- both levels, so a new metadata writer is dark on the desktop wire until a
-- migration deliberately opens it. The resulting boundary is no wider than what
-- the web shell already hands its own client from `/api/messages`.
--
-- Client trust: `atum.messages.metadata` has been server-only since 0012
-- revoked the authenticated insert grant, and 0046 pins that revocation. The
-- allowlist below is therefore a second fence, not the only one.

create or replace function atum.desktop_message_metadata_json(source jsonb)
returns jsonb
language sql
immutable
set search_path = ''
as $$
  -- `jsonb_object_agg` over an explicit key list keeps unknown keys out by
  -- construction: anything not named here cannot appear in the result.
  select nullif(
    case when jsonb_typeof(source -> 'specialist_dispatch') = 'object' then
      jsonb_build_object('specialist_dispatch', (
        select coalesce(jsonb_object_agg(entry.key, entry.value), '{}'::jsonb)
        from jsonb_each(source -> 'specialist_dispatch') entry
        -- Render state only. `job_id` and `retry_generation` stay host-side.
        where entry.key in ('state', 'specialist', 'error_code')
      ))
    else '{}'::jsonb end
    ||
    case when jsonb_typeof(source -> 'andy_memory') = 'object' then
      jsonb_build_object('andy_memory', (
        select coalesce(jsonb_object_agg(entry.key, entry.value), '{}'::jsonb)
        from jsonb_each(source -> 'andy_memory') entry
        -- Exactly 0043's content-free render projection; no memory bytes, no
        -- entry ids, no grant versions can ride along under this key.
        where entry.key in ('v', 'outcome', 'used')
      ))
    else '{}'::jsonb end
    ||
    case when jsonb_typeof(source -> 'agent_session') = 'object' then
      jsonb_build_object('agent_session', (
        select coalesce(jsonb_object_agg(entry.key, entry.value), '{}'::jsonb)
        from jsonb_each(source -> 'agent_session') entry
        -- The same three fields the web shell already exposes to its client.
        where entry.key in ('session_id', 'request_id', 'state')
      ))
    else '{}'::jsonb end,
    '{}'::jsonb
  );
$$;

comment on function atum.desktop_message_metadata_json(jsonb) is
  'Server-owned allowlist projection of atum.messages.metadata for the desktop wire. '
  'Returns null when no safe key is present.';

revoke all on function atum.desktop_message_metadata_json(jsonb) from public, anon, authenticated;
grant execute on function atum.desktop_message_metadata_json(jsonb) to service_role;

-- Forward replacement of the 0046 wire projection. Every other field keeps its
-- 0046 shape byte for byte; `metadata` is the only addition.
create or replace function atum.desktop_message_json(target_message_id uuid)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object(
    'id', message.id,
    'conversation_id', message.conversation_id,
    'sender', jsonb_build_object('type', message.sender_type, 'id', message.sender_id),
    'content', case when message.recalled_at is null then message.content else '' end,
    'kind', message.kind,
    'attachments', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', attachment.id, 'filename', attachment.filename,
        'content_type', attachment.content_type, 'byte_size', attachment.byte_size,
        'sha256', attachment.sha256, 'status', attachment.status
      ) order by attachment.created_at, attachment.id)
      from atum.messaging_attachments attachment
      where attachment.message_id = message.id and attachment.status = 'ready'
    ), '[]'::jsonb),
    'reply_to_message_id', message.reply_to_message_id,
    'forwarded_from', case when message.forwarded_from_message_id is null then null
      else jsonb_build_object('message_id', message.forwarded_from_message_id) end,
    'reactions', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', reaction.id, 'emoji', reaction.emoji, 'user_id', reaction.user_id,
        'created_at', reaction.created_at
      ) order by reaction.created_at, reaction.id)
      from atum.message_reactions reaction where reaction.message_id = message.id
    ), '[]'::jsonb),
    'version', message.version,
    'metadata', atum.desktop_message_metadata_json(message.metadata),
    'created_at', message.created_at,
    'edited_at', message.edited_at,
    'recalled_at', message.recalled_at,
    'delivery', 'sent'
  )
  from atum.messages message where message.id = target_message_id;
$$;
