begin;
set local lock_timeout='10s';

do $$ begin
  if exists(select 1 from atum_private.company_private_cos_erasure_intents) then
    raise exception '0404 rollback requires every private CoS erasure intent to be preserved';
  end if;
end $$;

drop function atum.company_private_cos_controller(uuid,text,uuid,text,jsonb);
alter function atum_private.company_private_cos_controller_pre_0404(uuid,text,uuid,text,jsonb)
  set schema atum;
alter function atum.company_private_cos_controller_pre_0404(uuid,text,uuid,text,jsonb)
  rename to company_private_cos_controller;
revoke all on function atum.company_private_cos_controller(uuid,text,uuid,text,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.company_private_cos_controller(uuid,text,uuid,text,jsonb)
  to service_role;
do $rollback_operator$
begin
  if exists(select 1 from pg_roles where rolname='ledger_operator') then
    execute 'revoke all on function atum.company_private_cos_controller(uuid,text,uuid,text,jsonb) from ledger_operator';
    execute 'grant execute on function atum.company_private_cos_controller(uuid,text,uuid,text,jsonb) to ledger_operator';
  end if;
end
$rollback_operator$;

drop function atum.company_private_cos_erasure_worker(uuid,jsonb);
drop function atum.company_private_cos_erasure_claim(uuid,integer);
drop function atum_private.company_private_cos_erasure_controller(uuid,text,uuid,jsonb);
drop function atum_private.company_private_cos_erasure_json(
  atum_private.company_private_cos_erasure_intents,uuid,uuid);
drop function atum_private.company_private_cos_erasure_authorize_one(uuid);
drop table atum_private.company_private_cos_erasure_runner;
drop table atum_private.company_private_cos_erasure_intents;

alter table atum_private.company_private_cos_controller_receipts
  drop constraint company_private_cos_controller_receipts_resource_check,
  add constraint company_private_cos_controller_receipts_resource_check check(resource in (
    'ready','authority','dispatched','commit','outbox','published','stop','receipt','recover',
    'greeting','erase','purge'));
commit;
