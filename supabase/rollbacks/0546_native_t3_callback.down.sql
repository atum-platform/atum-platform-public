begin;
drop function atum.host_native_t3_session_put(text,jsonb),atum.host_native_t3_session_take(text);
drop table atum_private.host_native_t3_sessions;
commit;
