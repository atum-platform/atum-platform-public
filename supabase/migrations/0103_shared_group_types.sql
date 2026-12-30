-- Commit enum additions before 0104 uses their values. Existing rooms retain
-- their original context policy; no private history is converted or backfilled.
alter type atum.participant_type add value if not exists 'assistant';
alter type atum.conversation_context_mode add value if not exists 'shared_group';
