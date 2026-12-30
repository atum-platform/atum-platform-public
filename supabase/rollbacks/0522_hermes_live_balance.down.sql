-- Return the wallet to its 0151 projection and remove the display cache.
-- Nothing depends on the cache: the next poll recomputes it, and the balance falls
-- back to the ledger wallet. A worker still running the 0522 image notices the
-- missing columns per tick and skips the update, so no restart is required and no
-- tick fails. Grants on atum.matrix_wallet keep their existing owner and ACLs.
begin;
set local lock_timeout = '5s';

create or replace function atum.matrix_wallet(p_owner uuid) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  claim ledger.allowance_claims;
begin
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active';
  if not found then raise exception 'matrix_denied'; end if;
  select * into claim from ledger.allowance_claims where principal = p_owner;
  return jsonb_build_object(
    'unit', 'micro_proton',
    'balances', ledger._balances(p_owner),
    'allowance', case when claim.principal is null then null else jsonb_build_object(
      'kind', claim.kind, 'state', claim.state, 'amount', claim.amount, 'granted_at', claim.granted_at) end,
    'checkout_open', coalesce((select s.checkout_open from ledger.settings s), false));
end $$;
drop function if exists atum_private.hermes_unbilled_micro_protons(uuid);
alter table atum_private.hermes_usage_keys
  drop column if exists observed_micro_usd,
  drop column if exists observed_at;
commit;
