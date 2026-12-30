-- Google training revocation fences only calls carrying Google-derived context.
-- Rewrite the existing OID so ACLs, SECURITY DEFINER and search_path survive.
begin;
do $migration$
declare
 definition text;
 before_text text := $old$ if exists(select 1 from atum_private.provider_training_confirmations where owner=p_owner and pending_revoke is not null)
  then raise exception 'subscription_revoked'; end if;$old$;
 after_text text := $new$ if p_google and exists(select 1 from atum_private.provider_training_confirmations where owner=p_owner and pending_revoke is not null)
  then raise exception 'subscription_revoked'; end if;$new$;
begin
 select pg_get_functiondef('atum.host_chatgpt_relay(uuid,uuid,text,uuid,uuid,bigint,uuid,uuid,bigint,boolean,bigint,text)'::regprocedure) into definition;
 if (length(definition)-length(replace(definition,before_text,'')))/length(before_text) <> 1 then
  raise exception '0502 host_chatgpt_relay body drift';
 end if;
 execute replace(definition,before_text,after_text);
 if exists(select 1 from pg_roles where rolname='atum_host_bridge') then
  grant execute on function atum.host_chatgpt_relay(uuid,uuid,text,uuid,uuid,bigint,uuid,uuid,bigint,boolean,bigint,text) to atum_host_bridge;
 end if;
end $migration$;
notify pgrst,'reload schema';
commit;
