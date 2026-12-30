begin;
-- Inert rollback only: never discard an account, refresh claim or audit history.
do $$ begin
 if exists(select 1 from atum_private.provider_connections where provider='openai_codex')
 or exists(select 1 from atum_private.provider_connection_audit where provider='openai_codex'
   or action not in ('connect','revoke','erase','edge_refused')) then
 raise exception '0456 rollback refused: OAuth records exist'; end if;
end $$;
drop function atum.provider_oauth_connect(uuid,text,integer,timestamptz,integer),
 atum.provider_oauth_prepare(uuid),atum.provider_oauth_finish(uuid,uuid,uuid,text,text,timestamptz,integer),
 atum.provider_oauth_disconnect(uuid);
drop table atum_private.provider_connection_policy;
alter table atum_private.provider_connections
 drop column connection_id,drop column token_expires_at,drop column token_lifetime_seconds,
 drop column oauth_health,drop column refresh_attempt,drop column refresh_started_at,
 drop column refresh_lease_until,drop column refresh_tries,drop column lost_answer_retries;
alter table atum_private.provider_connections drop constraint provider_connections_provider_check;
alter table atum_private.provider_connections add constraint provider_connections_provider_check check(provider in ('opencode_go'));
alter table atum_private.provider_connection_audit drop constraint provider_connection_audit_provider_check;
alter table atum_private.provider_connection_audit add constraint provider_connection_audit_provider_check check(provider in ('opencode_go'));
alter table atum_private.provider_connection_audit drop constraint provider_connection_audit_action_check;
alter table atum_private.provider_connection_audit add constraint provider_connection_audit_action_check check(action in ('connect','revoke','erase','edge_refused'));
commit;
