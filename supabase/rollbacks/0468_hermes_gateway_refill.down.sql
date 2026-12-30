begin;
set local lock_timeout='10s';
-- Deploy the predecessor billing worker first. Never erase a refill receipt,
-- including a refused attempt: replay and forensic identity must survive.
do $$ begin
 if exists(select 1 from atum_private.hermes_gateway_refills) then
  raise exception '0468 rollback refused: refill receipts remain';
 end if;
end $$;
drop table atum_private.hermes_gateway_refills;
drop function atum_private.hermes_gateway_refill_binding();
alter table atum_private.hermes_usage_keys drop constraint hermes_refill_scope;
commit;
