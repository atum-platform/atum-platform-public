begin;
-- 0404 is deliberately held on production; keep its extension inert there.
do $held_0404$ begin
  if to_regclass('atum_private.company_private_cos_erasure_intents') is null then
    return;
  end if;
do $$ begin
 if exists(select 1 from atum_private.company_host_erasure_receipts) then
   raise exception '0472 rollback refused: host erasure evidence exists';end if;
end $$;
drop function atum.company_host_erasure(uuid,uuid,text,jsonb,text),atum.company_host_erasure_witnesses(uuid);
drop table atum_private.company_host_erasure_receipts;
end $held_0404$;
commit;
