alter table atum.handles
  add column assistant_name text;

-- Turn and mention retries reuse their source message as an idempotency key.
-- These indexes close the race between the route's lookup and insert without
-- changing the public message shape.
create unique index messages_specialist_turn_id_unique
  on atum.messages (conversation_id, sender_id, (metadata ->> 'turn_id'))
  where sender_type = 'specialist'
    and kind = 'text'
    and metadata ? 'turn_id';

create unique index messages_troly_mention_unique
  on atum.messages (conversation_id, sender_id, (metadata ->> 'assistant_of'), (metadata ->> 'mention_message_id'))
  where sender_type = 'specialist'
    and sender_id = 'troly'
    and kind = 'text'
    and metadata ? 'assistant_of'
    and metadata ? 'mention_message_id';
