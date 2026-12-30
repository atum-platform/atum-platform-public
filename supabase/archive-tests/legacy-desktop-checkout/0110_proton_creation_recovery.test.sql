-- ARCHIVED (legacy desktop checkout, retired by 0191). Historical only: this fixture ran
-- inside supabase/tests/0109_proton_metered_spending.test.sql after its spending fixture
-- had created owner 10900000-0000-4000-8000-000000000101 and its wallet. It cannot run
-- against a database at or after 0191 (checkout cannot be enabled). See README.md.
-- BEGIN PROTON RECOVERY FIXTURE
do $$
declare owner_id uuid:='10900000-0000-4000-8000-000000000101'; first_order jsonb; second_order jsonb; first_claim jsonb; replay_claim jsonb; settled jsonb;
begin
  update atum_private.proton_commercial_settings set checkout_enabled=true,spending_ready=true,spending_enabled=true,
    terms_version='fixture-0110-terms',checkout_origin='https://checkout.atum.test';
  first_order:=atum.desktop_create_proton_order(owner_id,'protons-100k','10900000-0000-4000-8000-000000000201');
  first_claim:=atum.claim_proton_order_creation((first_order->>'id')::uuid);
  replay_claim:=atum.claim_proton_order_creation((first_order->>'id')::uuid);
  if first_claim->>'claimed'<>'true' or replay_claim->>'claimed'<>'false' or first_claim->'order'->>'creation_expires_at' is null
    or replay_claim->'order'->>'creation_expires_at'<>first_claim->'order'->>'creation_expires_at'
    or (first_claim->'order'->>'creation_expires_at')::timestamptz not between now()+interval '29 minutes' and now()+interval '31 minutes' then
    raise exception 'claim did not pin and replay one deadline'; end if;
  if (atum.record_proton_creation_rejection((first_order->>'id')::uuid,'provider_unauthorized')->>'status')<>'cancelled' then
    raise exception 'definite rejection did not cancel creation'; end if;
  second_order:=atum.desktop_create_proton_order(owner_id,'protons-100k','10900000-0000-4000-8000-000000000202');
  if second_order->>'status'<>'creating' then raise exception 'rejection did not allow next order'; end if;
  settled:=atum.record_proton_payment((first_claim->'order'->>'order_code')::bigint,'fixture-late-paid',95000,'paid','https://pay.payos.vn/web/fixture-late-paid');
  perform atum.record_proton_payment((first_claim->'order'->>'order_code')::bigint,'fixture-late-paid',95000,'paid','https://pay.payos.vn/web/fixture-late-paid');
  if settled->>'status'<>'paid' or (select count(*) from atum_private.proton_ledger where order_id=(first_order->>'id')::uuid)<>1 then
    raise exception 'late verified paid did not credit once'; end if;
end; $$;
-- END PROTON RECOVERY FIXTURE
