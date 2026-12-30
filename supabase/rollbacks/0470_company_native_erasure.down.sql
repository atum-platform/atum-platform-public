begin;
-- 0404 is deliberately held on production; keep its extension inert there.
do $held_0404$ begin
  if to_regclass('atum_private.company_private_cos_erasure_intents') is null then
    return;
  end if;
set local lock_timeout='10s';
-- Never discard a producer inventory, an unexpected observation, replay receipts
-- or a native-generation retention obligation. Occupied installations fix forward.
do $$ begin
  if exists(select 1 from atum_private.company_erasure_generations)
    or exists(select 1 from atum_private.company_erasure_witness_operations)
    or exists(select 1 from atum_private.company_private_cos_erasure_intents
      where native_required or native_inventory is not null or native_report is not null or native_discoveries<>'[]'::jsonb) then
    raise exception '0470 rollback refused: native erasure evidence exists';end if;
end $$;
drop trigger company_erasure_runtime_record on atum_private.agent_runtime;
drop trigger company_erasure_rejoin on atum_private.company_private_cos_pairs;
drop function atum_private.company_erasure_runtime_record(),atum_private.company_erasure_rejoin(),
  atum_private.company_erasure_reopen(uuid,uuid),atum_private.company_erasure_unexpected(jsonb,jsonb),atum.company_private_cos_erasure_inventory(uuid,jsonb),
  atum.company_private_cos_erasure_refresh(uuid),atum.company_private_cos_erasure_claim(uuid,integer),
  atum.company_private_cos_erasure_worker(uuid,jsonb);
alter function atum_private.company_private_cos_erasure_claim_pre_0470(uuid,integer) set schema atum;
alter function atum.company_private_cos_erasure_claim_pre_0470(uuid,integer) rename to company_private_cos_erasure_claim;
alter function atum_private.company_private_cos_erasure_worker_pre_0470(uuid,jsonb) set schema atum;
alter function atum.company_private_cos_erasure_worker_pre_0470(uuid,jsonb) rename to company_private_cos_erasure_worker;
grant execute on function atum.company_private_cos_erasure_claim(uuid,integer),atum.company_private_cos_erasure_worker(uuid,jsonb) to service_role;
drop table atum_private.company_erasure_witness_operations,atum_private.company_erasure_generations;
alter table atum_private.company_private_cos_erasure_intents drop column native_required,drop column native_inventory,drop column native_report,drop column native_discoveries;
end $held_0404$;
commit;
