begin;
set local lock_timeout = '10s';

do $guard$
begin
  if to_regclass('atum_private.app_onboarding_first_value_deliveries') is not null
    and exists(select 1 from atum_private.app_onboarding_first_value_deliveries) then
    raise exception '0260 rollback refused: first-value delivery obligations exist';
  end if;
end $guard$;

drop function if exists atum.app_bot_onboarding_first_value(uuid,text,text,uuid,text,uuid,uuid,text);
drop function if exists atum.prepare_app_onboarding_first_value_delivery(uuid,uuid,jsonb);
drop function if exists atum_private.app_onboarding_first_value_current(uuid);
drop trigger if exists app_claim_enqueue_onboarding_first_value on atum.app_claim_lifecycle_outbox;
drop function if exists atum_private.enqueue_app_onboarding_first_value();
drop function if exists atum.settle_app_onboarding_first_value_delivery(uuid,uuid,boolean,text,text,text,text,integer);
drop function if exists atum.claim_app_onboarding_first_value_delivery(integer,text);
drop table if exists atum_private.app_onboarding_first_value_deliveries;

commit;
