-- Roll 0392 back, only before any member has funded a company. Ledger operations are
-- append-only, and a transfer is final, so once a transfer exists this file refuses.
--
-- Reverse order only: roll back any later migration that replaced the ledger kind
-- constraint or atum.matrix_wallet_history first. This file restores the saved
-- predecessors only while both objects are still exactly what 0392 installed (the kind
-- set 0392 derived, and its history body md5); a successor's drift is refused rather
-- than overwritten.
begin;
set local lock_timeout='10s';

do $guard$
begin
  if to_regclass('ledger.company_member_transfers') is null
    or to_regclass('atum_private.company_member_fund_predecessors') is null
    or to_regprocedure('atum.company_wallet_fund_from_member(uuid,uuid,jsonb)') is null then
    raise exception '0392 rollback refused: migration is not fully applied';
  end if;
  if exists(select 1 from ledger.company_member_transfers)
    or exists(select 1 from ledger.operations where kind='company_member_transfer') then
    raise exception '0392 rollback refused: member transfers exist';
  end if;
  if (select count(*) from atum_private.company_member_fund_predecessors)<>2 then
    raise exception '0392 rollback refused: predecessors are incomplete';
  end if;
  -- The live constraint must be exactly what 0392 installed: its saved predecessor plus
  -- the one added kind. A later migration's constraint is never overwritten.
  if (select pg_get_constraintdef(oid) from pg_constraint
      where conname='operations_kind_check' and conrelid='ledger.operations'::regclass)
    is distinct from (select regexp_replace(definition,'\]\)\)\)$',', ''company_member_transfer''::text])))')
      from atum_private.company_member_fund_predecessors
      where object_name='ledger.operations.operations_kind_check') then
    raise exception '0392 rollback refused: operations_kind_check is not 0392''s (roll back the later migration first)';
  end if;
  if (select md5(prosrc) from pg_proc
      where oid='atum.matrix_wallet_history(uuid,integer,timestamptz,uuid)'::regprocedure)
    <> '44db23e64cb6a01444fc937371d87ec8' then
    raise exception '0392 rollback refused: matrix_wallet_history is not 0392''s (roll back the later migration first)';
  end if;
end
$guard$;

drop function atum.company_wallet_fund_from_member(uuid,uuid,jsonb);
drop function atum_private.company_member_transfer_projection(ledger.company_member_transfers);
drop table ledger.company_member_transfers;

do $restore$
declare v_definition text; v_md5 text;
begin
  select definition into strict v_definition from atum_private.company_member_fund_predecessors
    where object_name='ledger.operations.operations_kind_check';
  alter table ledger.operations drop constraint operations_kind_check;
  execute 'alter table ledger.operations add constraint operations_kind_check '||v_definition;
  select definition,prosrc_md5 into strict v_definition,v_md5 from atum_private.company_member_fund_predecessors
    where object_name='atum.matrix_wallet_history(uuid,integer,timestamptz,uuid)';
  execute v_definition;
  if (select md5(prosrc) from pg_proc
      where oid='atum.matrix_wallet_history(uuid,integer,timestamptz,uuid)'::regprocedure)<>v_md5 then
    raise exception '0392 rollback: matrix_wallet_history was not restored exactly';
  end if;
end
$restore$;

drop table atum_private.company_member_fund_predecessors;

commit;
