-- Owner decision 2026-11-19: five-percent settlement steps plus a live balance.
--
-- The step change is the worker's (atum_gateway.usage_billing recharge cadence); it
-- needs no schema. This migration carries the display half: the billing poll caches
-- the cumulative usage it last read, and the Matrix wallet can subtract usage that
-- is spent but not yet billed, so the owner's balance follows the burn instead of
-- dropping when a settlement lands.
--
-- Display only. Settlement, limit()/replenishment_due, the $2 exposure bound, loss
-- stops, wallet shortfall absorption and the raise budget do not read this column;
-- they keep using the settled watermark in `state`. `balances` in the wallet keeps
-- its exact ledger meaning (available = paid + earned + promo) for existing readers.
begin;
set local lock_timeout = '5s';

-- The rollback restores the 0151 body verbatim. Refuse held or patched
-- histories that would require a different wallet definition.
do $$
declare v_hash text;
begin
  select md5(prosrc) into v_hash from pg_catalog.pg_proc
    where oid = to_regprocedure('atum.matrix_wallet(uuid)');
  if v_hash is distinct from '8f4c22a7d7c326e6eba94b79d1b53d4f' then
    raise exception '0522 refused: atum.matrix_wallet(uuid) predecessor drift (md5 %)', v_hash;
  end if;
end $$;

alter table atum_private.hermes_usage_keys
  add column observed_micro_usd bigint check (observed_micro_usd >= 0),
  add column observed_at timestamptz;
comment on column atum_private.hermes_usage_keys.observed_micro_usd is
  'Cumulative provider usage in micro-USD as the billing poll last read it. A display cache for the live balance; never money authority.';

-- Same conversion as atum_gateway.pricing.usd_to_micro_protons at the approved
-- 27,000 VND/USD x 15,000 bps: micro-USD x usd_vnd_rate x markup_bps / 10,000,
-- rounded up once, from the commercial settings the wallet already quotes as
-- ai_protons_per_usd. At most one live chat and one live video key per payer
-- (0508's hermes_one_spendable_key), so this reads at most two rows.
create function atum_private.hermes_unbilled_micro_protons(p_owner uuid) returns bigint
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select case when u.stale then null else ceil(coalesce(u.micro_usd,0)::numeric
    * coalesce(r.usd_vnd_rate,27000) * coalesce(r.ai_markup_bps,15000) / 10000)::bigint end
  from (
    select sum(greatest(0, k.observed_micro_usd - coalesce((k.state->>'settled')::bigint,0))) as micro_usd,
      bool_or(k.observed_micro_usd is null or k.observed_at is null
        or k.observed_at < statement_timestamp() - interval '2 minutes') as stale
    from atum_private.hermes_usage_keys k
    where k.payer=p_owner and (k.state->>'final')::boolean is not true
  ) u
  left join atum_private.proton_commercial_settings r on r.singleton
$$;
revoke all on function atum_private.hermes_unbilled_micro_protons(uuid) from public,anon,authenticated;

-- Additive to the 0151 contract: the two new keys are top-level, so `balances`
-- stays byte-compatible with the shipped native decoders, which reject a
-- changed `available` but ignore unknown top-level keys.
create or replace function atum.matrix_wallet(p_owner uuid) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  claim ledger.allowance_claims;
  result jsonb;
begin
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active';
  if not found then raise exception 'matrix_denied'; end if;
  select * into claim from ledger.allowance_claims where principal = p_owner;
  -- One statement snapshot: a settlement cannot land between the wallet read and
  -- the unbilled read and show the debit and its own unbilled usage together.
  select jsonb_build_object(
    'unit', 'micro_proton',
    'balances', b.balances,
    'unbilled_micro_protons', u.unbilled,
    'spendable_micro_protons', case when u.unbilled is not null
      then greatest(0, (b.balances->>'available')::bigint - u.unbilled) end,
    'allowance', case when claim.principal is null then null else jsonb_build_object(
      'kind', claim.kind, 'state', claim.state, 'amount', claim.amount, 'granted_at', claim.granted_at) end,
    'checkout_open', coalesce((select s.checkout_open from ledger.settings s), false))
  into result
  from (select ledger._balances(p_owner) as balances) b,
       (select atum_private.hermes_unbilled_micro_protons(p_owner) as unbilled) u;
  return result;
end $$;

commit;
