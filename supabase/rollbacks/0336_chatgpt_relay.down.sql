-- Roll back 0336 ChatGPT relay to the exact 0335 function surface.
begin;

do $$ begin
  if exists(select 1 from atum_private.chatgpt_relays where state='enabled') then
    raise exception '0336 rollback refused: an enabled ChatGPT relay exists';
  end if;
  if exists(select 1 from atum_private.matrix_chatgpt_model_choices) then
    raise exception '0336 rollback refused: a ChatGPT model choice exists';
  end if;
  if exists(select 1 from atum_private.cloud_model_grants where model_source='chatgpt_plan'
      and stopped_at is null and expires_at>clock_timestamp()) then
    raise exception '0336 rollback refused: a live ChatGPT relay grant exists';
  end if;
end $$;

drop function atum_private.cloud_health_retention(integer);
alter function atum_private.cloud_health_retention_pre_0336(integer) rename to cloud_health_retention;

drop function atum.cloud_model_grant_check(text,uuid,text);
alter function atum.cloud_model_grant_check_pre_0336(text,uuid,text) rename to cloud_model_grant_check;
drop function atum.matrix_model_destination_write(uuid,uuid,jsonb);
alter function atum.matrix_model_destination_write_pre_0336(uuid,uuid,jsonb) rename to matrix_model_destination_write;
drop function atum_private.matrix_model_destination_snapshot(uuid,uuid);
alter function atum_private.matrix_model_destination_snapshot_pre_0336(uuid,uuid) rename to matrix_model_destination_snapshot;
drop function atum_private.matrix_model_apply_grant(jsonb,uuid);
alter function atum_private.matrix_model_apply_grant_pre_0336(jsonb,uuid) rename to matrix_model_apply_grant;
drop function atum_private.matrix_model_grant_resolve(uuid,uuid);
alter function atum_private.matrix_model_grant_resolve_pre_0336(uuid,uuid) rename to matrix_model_grant_resolve;

drop trigger matrix_atum_choice_clear_chatgpt on atum_private.matrix_model_choices;
drop trigger matrix_subscription_choice_clear_chatgpt on atum_private.matrix_subscription_model_choices;
drop trigger matrix_chatgpt_choice_clear_others on atum_private.matrix_chatgpt_model_choices;
drop trigger matrix_chatgpt_choice_bump on atum_private.matrix_chatgpt_model_choices;
drop function atum_private.matrix_atum_choice_clear_chatgpt();
drop function atum_private.matrix_subscription_choice_clear_chatgpt();
drop function atum_private.matrix_chatgpt_choice_clear_others();
drop function atum_private.matrix_chatgpt_choice_bump();

drop function atum.chatgpt_relay_erase(uuid);
drop function atum.chatgpt_relay_disable(uuid,jsonb);
drop function atum.chatgpt_relay_enable(uuid,jsonb);
drop function atum.chatgpt_relay_status(uuid);
drop function atum_private.chatgpt_relay_status_json(uuid);
drop function atum_private.chatgpt_relay_catalog_digest(uuid);

update atum_private.cloud_model_grants set model_source='atum',subscription_model=null,
  subscription_connection_revision=null,relay_device_service_id=null,relay_revision=null,
  model_max_turn_micro_protons=greatest(1,model_max_turn_micro_protons)
  where model_source='chatgpt_plan';

alter table atum_private.cloud_model_grants
  drop constraint cloud_model_grants_subscription_zero_protons,
  drop constraint cloud_model_grants_subscription_shape,
  drop constraint cloud_model_grants_model_source_check,
  drop column relay_revision,
  drop column relay_device_service_id,
  add constraint cloud_model_grants_model_source_check check(model_source in ('atum','opencode_go')),
  add constraint cloud_model_grants_subscription_shape check(
    (model_source='opencode_go')=(subscription_model is not null and subscription_connection_revision is not null)),
  add constraint cloud_model_grants_subscription_zero_protons
    check((model_source='opencode_go')=(model_max_turn_micro_protons=0));

drop table atum_private.matrix_chatgpt_model_choices;
drop table atum_private.chatgpt_relay_requests;
drop table atum_private.chatgpt_relay_models;
drop table atum_private.chatgpt_relays;
drop table atum_private.chatgpt_relay_audit;

grant execute on function atum.matrix_model_destination_write(uuid,uuid,jsonb) to service_role;
grant execute on function atum.cloud_model_grant_check(text,uuid,text) to ledger_service;

commit;
