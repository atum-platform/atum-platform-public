begin;
do $$ declare d text; begin
 if exists(select 1 from atum_private.company_store_actions) or exists(select 1 from ledger.holds h join atum.principals p on p.id=h.principal where p.kind='organization' and h.purpose='purchase') then
  raise exception '0420 rollback refused: company purchases exist';
 end if;
 if md5((select prosrc from pg_proc where oid='ledger.hold(uuid,bigint,text,text)'::regprocedure)) <> '4ff6920ef9e3457656824257eee8d70e' then raise exception '0420 rollback refused: successor hold body'; end if;
 select definition into strict d from atum_private.company_store_predecessor; execute d;
end $$;
drop function atum.company_store_recover(uuid,uuid,uuid),atum.company_store_runtime(uuid,uuid),
 atum.company_store_cancel_record(uuid,uuid,uuid,uuid,text),atum.company_store_shortfall(uuid,uuid,bigint),
 atum.company_store_receipts(uuid,uuid),atum.company_store_finish(uuid,uuid,uuid,jsonb),
 atum.company_store_begin(uuid,uuid,uuid,jsonb),atum_private.company_store_target(uuid,jsonb),
 atum.company_store_authorize(uuid,uuid,boolean);
drop table atum_private.company_store_actions,atum_private.company_store_predecessor;
commit;
