-- Rolls 0151 back to 0144's starter grant. Refused once the founding allowance has been
-- used: a founding grant or any deferred claim is a promise to a person that dropping the
-- claims would forget. Also refused once any grant differs from 0144's own (10,000
-- Protons, reason 'starter'), for example after the policy's standard amount changed:
-- 0144's function would replay that person's key with other arguments and fail with
-- ledger_idempotency_conflict. Forward-fix instead. Protons already granted stay on the
-- ledger either way; nothing here moves money.
begin;
lock table ledger.allowance_claims in access exclusive mode;
select pg_advisory_xact_lock(hashtextextended('atum.matrix_starter_grant', 0));
do $$begin
  if exists (select 1 from ledger.allowance_claims where kind = 'founding' or state = 'deferred') then
    raise exception 'founding or deferred allowance claims exist; preserve them and forward-fix';
  end if;
  if exists (select 1 from ledger.allowance_claims c join ledger.operations o on o.id = c.operation
      where c.amount <> 10000 * 1000000::bigint or o.result ->> 'reason' is distinct from 'starter') then
    raise exception 'an allowance differs from 0144''s starter grant; forward-fix instead';
  end if;
end$$;
drop function atum.matrix_wallet_history(uuid, integer, timestamptz, uuid);
drop function atum.matrix_wallet(uuid);
-- 0144's body, verbatim.
create or replace function atum.matrix_starter_grant(p_owner uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_key text := 'starter:' || p_owner::text;
  v_today integer;
  r jsonb;
begin
  if not exists (select 1 from ledger.operations where kind = 'grant_promo' and idempotency_key = v_key) then
    perform pg_advisory_xact_lock(hashtextextended('atum.matrix_starter_grant', 0));
    select count(*) into v_today from ledger.operations
      where kind = 'grant_promo' and idempotency_key like 'starter:%' and created_at >= date_trunc('day', now());
    if v_today >= 200 then return jsonb_build_object('state', 'deferred'); end if;
  end if;
  r := ledger.grant_promo(p_owner, 10000 * 1000000::bigint, 'starter', v_key);
  -- A replay returns the balances as of the first grant; the wallet reads live ones.
  return jsonb_build_object('state', 'granted', 'amount', r -> 'amount');
end $$;
drop index ledger.holds_principal_time;
drop trigger allowance_claims_guard on ledger.allowance_claims;
drop table ledger.allowance_claims;
drop function ledger._guard_allowance_claim();
drop table ledger.allowance_policy;
alter table ledger.settings drop column checkout_open;
commit;
