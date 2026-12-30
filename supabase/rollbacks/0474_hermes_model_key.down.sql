begin;
-- Require operator retirement before discarding live custody.
do $$ begin
 if exists(select 1 from atum_private.hermes_usage_keys where sealed_key is not null
 and (state->>'final')::boolean is not true) then
 raise exception 'hermes_final_settlement_required'; end if;
end $$;
drop function atum_private.hermes_provision_notice(uuid,uuid,boolean);
drop trigger hermes_billing_alert on atum_private.hermes_billing_pages;
drop function atum_private.hermes_billing_alert();
drop table atum_private.hermes_provision_writes;
drop trigger hermes_model_key_wake on atum_private.agent_runtime;
drop function atum_private.hermes_model_key_wake();
drop function atum.host_model_key_check(uuid,uuid,text,uuid,uuid,bigint);
alter table atum_private.hermes_usage_keys drop column sealed_key;
commit;
