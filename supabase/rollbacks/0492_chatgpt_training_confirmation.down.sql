-- Roll back 0493 first. This intentionally erases confirmation/audit/admission state.
begin;
do $$ begin
 if to_regclass('cron.job') is not null then perform cron.unschedule(jobid) from cron.job where jobname='atum-chatgpt-relay-retention'; end if;
end $$;
drop function atum_private.chatgpt_relay_prune();
drop function atum_private.operator_erase_account_provider_location_state(uuid);
alter function atum_private.operator_erase_account_provider_location_state_pre_0492(uuid)
 rename to operator_erase_account_provider_location_state;
drop function atum.host_chatgpt_relay(uuid,uuid,text,uuid,uuid,bigint,uuid,uuid,bigint,boolean,bigint,text);
drop function atum.provider_training_confirmation(uuid,text,jsonb);
drop function atum_private.training_confirmation_json(uuid);
drop table atum_private.chatgpt_relay_admissions;
drop table atum_private.provider_training_confirmation_audit;
drop table atum_private.provider_training_confirmations;
drop trigger chatgpt_relay_connection_rotate on atum_private.chatgpt_relays;
drop function atum_private.chatgpt_relay_connection_rotate();
alter table atum_private.chatgpt_relays drop column connection_id;
commit;
