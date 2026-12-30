-- Remove the company-starter grant authority only before it has moved money.
-- Promotional ledger operations are append-only and are never silently undone.
begin;
set local lock_timeout='10s';

do $guard$
begin
  if to_regclass('ledger.company_starter_claims') is null
    or to_regprocedure('atum.matrix_allowance_identity_bind(uuid,text,bytea)') is null then
    raise exception '0360 rollback refused: migration is not fully applied';
  end if;
  if exists(select 1 from ledger.company_starter_claims) then
    raise exception '0360 rollback refused: company starter grants exist';
  end if;
end
$guard$;

drop function atum.matrix_allowance_identity_bind(uuid,text,bytea);
drop function atum.matrix_allowance_identity_status(uuid);
drop trigger company_starter_capture on atum_private.company_workspaces;
drop function atum_private.company_starter_backfill();
drop function atum_private.company_starter_capture();
drop function atum_private.company_starter_grant_for_identity(bytea);
drop table ledger.company_starter_claims;
drop table ledger.company_starter_candidates;
drop table ledger.allowance_identity_bindings;
alter table ledger.allowance_policy drop column company_starter_amount;

commit;
