begin;
create extension if not exists pgtap with schema extensions;
select plan(2);
select ok(not has_function_privilege('authenticated','atum.record_owner_managed_provider_usage(uuid,jsonb)','EXECUTE')
  and not has_table_privilege('authenticated','atum.owner_managed_provider_attempts','UPDATE'),
  'gateway cost evidence remains service-only');

-- BEGIN OPENROUTER FIXTURE
insert into auth.users(id) values ('11400000-0000-4000-8000-000000000001');
insert into atum.account_memberships(user_id,status,email_verified)
values ('11400000-0000-4000-8000-000000000001','active',true);

do $$
declare
  subject uuid := '11400000-0000-4000-8000-000000000001';
  reservation jsonb; legacy jsonb; attempt jsonb; result jsonb; evidence jsonb; bad jsonb;
  target_reservation uuid; attempt_id uuid; old_balance numeric; old_hold numeric;
begin
  perform atum.set_owner_managed_dispatch_enabled(true,'0114 fixture');
  update atum.owner_managed_model_control set daily_new_grant_limit=1000;
  update atum_private.proton_commercial_settings set checkout_enabled=false, spending_enabled=true,
    usd_vnd_rate=27000,ai_markup_bps=15000;
  perform set_config('request.jwt.claim.sub',subject::text,true);

  -- A reservation made before the catalog cutover must remain native.
  legacy := atum.reserve_owner_managed_alias('binh-minh');
  update atum.owner_managed_model_aliases set provider='openrouter',provider_route='nextbit/fp8',
    provider_model='deepseek/deepseek-v4-flash',provider_price_book_version='openrouter-fixture-20260909',
    alias_version='binh-minh-openrouter-fixture',rate_cache_hit_100_picodollars=350,
    rate_cache_miss_100_picodollars=1500,rate_output_100_picodollars=3500
    where access_alias='binh-minh';
  perform atum.consume_owner_managed_dispatch_claim((legacy->>'claim_id')::uuid);
  attempt := atum.authorize_owner_managed_provider_call((legacy->>'reservation_id')::uuid,subject,100);
  if attempt->>'provider'<>'deepseek' or attempt->>'provider_model'<>'deepseek-v4-flash' then
    raise exception 'cutover rewrote a native reservation'; end if;
  perform atum.void_owner_managed_provider_attempt((attempt->>'attempt_id')::uuid,'fixture unsent native request');
  perform atum.finalize_owner_managed_unbilled_reservation((legacy->>'reservation_id')::uuid,subject,'fixture unsent native request');

  reservation := atum.reserve_owner_managed_alias('binh-minh');
  target_reservation := (reservation->>'reservation_id')::uuid;
  if (select provider_route from atum.owner_managed_reservations where id=target_reservation)<>'nextbit/fp8' then
    raise exception 'route was not snapshotted'; end if;
  perform atum.consume_owner_managed_dispatch_claim((reservation->>'claim_id')::uuid);
  -- Operator updates cannot reroute or reprice this already reserved turn.
  update atum.owner_managed_model_aliases set provider_route='another/provider',
    rate_cache_miss_100_picodollars=3000 where access_alias='binh-minh';
  update atum_private.proton_commercial_settings set usd_vnd_rate=30000,ai_markup_bps=20000;
  attempt := atum.authorize_owner_managed_provider_call(target_reservation,subject,1000);
  attempt_id := (attempt->>'attempt_id')::uuid;
  if attempt->>'provider_route'<>'nextbit/fp8' or (attempt->>'rate_cache_miss_100_picodollars')::bigint<>1500 then
    raise exception 'authorization changed the original route or price cap'; end if;
  evidence := jsonb_build_object('provider_request_id','gen-fixture-openrouter-1',
    'provider_model','deepseek/deepseek-v4-flash','prompt_tokens',100,
    'prompt_cache_hit_tokens',80,'prompt_cache_miss_tokens',20,'completion_tokens',10,
    'reasoning_tokens',2,'total_tokens',110,'provider_cost_usd','0.0001001');
  foreach bad in array array[
    evidence-'provider_cost_usd', evidence||'{"provider_cost_usd":null}'::jsonb,
    evidence||'{"provider_cost_usd":"NaN"}'::jsonb,
    evidence||'{"provider_cost_usd":"-0.01"}'::jsonb,
    evidence||'{"provider_cost_usd":"10001"}'::jsonb,
    evidence||'{"provider_cost_usd":0.01}'::jsonb,
    evidence||'{"provider_model":"different-model"}'::jsonb,
    evidence||'{"total_tokens":null}'::jsonb,
    evidence||'{"prompt_cache_hit_tokens":81}'::jsonb,
    evidence||'{"prompt_cache_hit_tokens":null}'::jsonb
  ] loop
    begin
      perform atum.record_owner_managed_provider_usage(attempt_id,bad);
      raise exception 'malformed gateway evidence accepted: %',bad;
    exception when sqlstate '22023' then
      if SQLERRM <> 'owner_managed_provider_usage_invalid' then raise; end if;
    end;
  end loop;
  perform atum.record_owner_managed_provider_usage(attempt_id,evidence);
  attempt := atum.authorize_owner_managed_provider_call(target_reservation,subject,1100);
  if (attempt->>'accrued_microcredits')::bigint<>101 then
    raise exception 'next-call hold used token estimates instead of observed gateway cost'; end if;
  -- Unknown cache counters are metadata, not a reason to overcharge.
  perform atum.record_owner_managed_provider_usage((attempt->>'attempt_id')::uuid,
    evidence||'{"provider_request_id":"gen-fixture-openrouter-2","prompt_cache_hit_tokens":null,"prompt_cache_miss_tokens":null}'::jsonb);
  select balance_protons into old_balance from atum_private.proton_wallets where user_id=subject;
  result := atum.settle_owner_managed_provider_run(target_reservation);
  if result->>'state'<>'settled' or (result->>'actual_microcredits')::bigint<>201 then
    raise exception 'gateway costs were not aggregated and rounded once'; end if;
  if (select balance_protons from atum_private.proton_wallets where user_id=subject)<>old_balance-8.1405
    or atum_private.proton_held(subject)<>0 then
    raise exception 'debit did not use the original 40500 Protons/USD snapshot'; end if;
  perform atum.settle_owner_managed_provider_run(target_reservation);
  if (select count(*) from atum_private.proton_spend_events where reservation_id=target_reservation) <> 1 then
    raise exception 'missing debit'; end if;
  if (select balance_protons from atum_private.proton_wallets where user_id=subject)<>old_balance-8.1405 then
    raise exception 'settlement replay double charged'; end if;

  reservation := atum.reserve_owner_managed_alias('binh-minh');
  target_reservation := (reservation->>'reservation_id')::uuid;
  perform atum.consume_owner_managed_dispatch_claim((reservation->>'claim_id')::uuid);
  attempt := atum.authorize_owner_managed_provider_call(target_reservation,subject,1000);
  begin
    perform atum.record_owner_managed_provider_usage((attempt->>'attempt_id')::uuid,evidence);
    raise exception 'one generation billed twice';
  exception when unique_violation then null; end;
  select held_protons into old_hold from atum_private.proton_usage_holds where reservation_id=target_reservation;
  result := atum.settle_owner_managed_provider_run(target_reservation);
  if result->>'state'<>'reconciliation_pending' or atum_private.proton_held(subject)<>old_hold then
    raise exception 'missing usage released the financial hold'; end if;
  perform atum.correct_owner_managed_reconciliation(target_reservation,0,'fixture operator verified unbilled duplicate');
  if atum_private.proton_held(subject)<>0 then raise exception 'verified correction retained hold'; end if;

  begin perform atum.reserve_owner_managed_alias('nguyet-thuc'); raise exception 'trial unlocked paid alias';
  exception when sqlstate '42501' then if SQLERRM<>'funding_required' then raise; end if; end;
  begin perform atum.reserve_owner_managed_alias('nhat-thuc'); raise exception 'reserved model unlocked';
  exception when sqlstate '42501' then if SQLERRM<>'model_reserved' then raise; end if; end;
end;
$$;
-- END OPENROUTER FIXTURE

select pass('OpenRouter real ledger, billing snapshots, replay, missing evidence and entitlement invariants passed');
select * from finish();
rollback;
