-- Idempotent rollback for 0645_contacts_agent_reach_unblock_v1.sql.
-- Drops ONLY the two new 0645 functions; leaves 0610 and 0643 objects untouched.
begin;
set local lock_timeout = '5s';

drop function if exists atum.agent_contact_unblock(uuid, uuid, text, boolean);
drop function if exists atum.agent_contact_blocks_list(uuid, uuid);

notify pgrst, 'reload schema';
commit;
