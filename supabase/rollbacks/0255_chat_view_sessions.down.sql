-- 0255 rollback: drop the chat-view session fence. The table holds only a device id, a MAS session id
-- and an expiry (no token, no content); the personal sessions it named expire within the hour on their
-- own, and a revoke through MAS is the operator's step if one must end sooner. A repeated rollback is a
-- no-op. Forward migration: supabase/migrations/0255_chat_view_sessions.sql.
begin;

drop function if exists atum.chat_view_erase(uuid);
drop function if exists atum.chat_view_abandon(uuid,uuid,text);
drop function if exists atum.chat_view_finish(uuid,uuid,text,timestamptz);
drop function if exists atum.chat_view_begin(uuid,text,text);
drop function if exists atum_private.chat_view_device();
drop table if exists atum_private.chat_view_sessions;

commit;
