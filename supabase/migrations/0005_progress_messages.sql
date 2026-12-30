alter table atum.messages
  add column kind text not null default 'text',
  add column payload jsonb;

alter table atum.messages
  add constraint messages_kind_check
  check (kind in ('text', 'progress'));

create unique index messages_progress_identity_unique
  on atum.messages (conversation_id, sender_id, (payload ->> 'progress_id'))
  where kind = 'progress' and payload ? 'progress_id';

-- Progress is a server-written message kind. Keep the authenticated insert
-- boundary explicit at both the privilege and row-policy layers.
revoke insert on atum.messages from authenticated;
grant insert (id, conversation_id, sender_type, sender_id, content, metadata, reply_to_message_id)
  on atum.messages to authenticated;

drop policy "users insert messages in own conversations" on atum.messages;
create policy "users insert text messages in own conversations"
  on atum.messages for insert
  with check (
    atum.is_conversation_participant(conversation_id)
    and sender_type = 'user'
    and sender_id = (select auth.uid())::text
    and kind = 'text'
    and payload is null
  );

-- No authenticated UPDATE policy or privilege is added. Progress payload
-- updates remain service-role-only and are delivered through Realtime under
-- the existing participant-scoped SELECT policy.
