-- Stop the chat-host publisher before withdrawing its export function.
begin;
drop function atum.invite_guard_agent_owners();
commit;
