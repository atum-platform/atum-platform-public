-- Symmetric rollback for 0349. Refuse to remove a successor's retention authority.
begin;

do $$ begin
  if to_regprocedure('atum.bot_api_storage_sweep_candidates(timestamp with time zone,integer)') is null
    or to_regprocedure('atum.bot_api_storage_retention_receipt()') is null
    or md5((select prosrc from pg_proc
      where oid='atum.bot_api_storage_sweep_candidates(timestamp with time zone,integer)'::regprocedure))
      is distinct from '4719b892c7093194f05cd422aae124b5'
    or md5((select prosrc from pg_proc
      where oid='atum.bot_api_storage_retention_receipt()'::regprocedure))
      is distinct from '3ba8935278c4c359e0f29fd86bccc7bf' then
    raise exception '0349 rollback refused: successor bodies changed';
  end if;
end $$;

drop function atum.bot_api_storage_sweep_candidates(timestamptz,integer);
drop function atum.bot_api_storage_retention_receipt();

commit;
