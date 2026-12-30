begin;

create extension if not exists pgtap with schema extensions;
select plan(2);

select ok(
  not has_table_privilege('authenticated', 'atum_private.proton_trial_grants', 'SELECT')
  and not has_table_privilege('authenticated', 'atum_private.proton_usage_holds', 'INSERT')
  and not has_table_privilege('authenticated', 'atum_private.proton_spend_events', 'UPDATE'),
  'authenticated callers have no direct private Proton grant, hold, or spend authority'
);

-- BEGIN PROTON SPENDING FIXTURE
-- Kept self-contained because populated-upgrade executes this file in Docker.
insert into auth.users(id) values
  ('10900000-0000-4000-8000-000000000101'),('10900000-0000-4000-8000-000000000102'),
  ('10900000-0000-4000-8000-000000000103'),('10900000-0000-4000-8000-000000000104'),
  ('10900000-0000-4000-8000-000000000105'),('10900000-0000-4000-8000-000000000106'),
  ('10900000-0000-4000-8000-000000000107'),('10900000-0000-4000-8000-000000000108'),
  ('10900000-0000-4000-8000-000000000109');
insert into atum.account_memberships(user_id,status,email_verified) values
  ('10900000-0000-4000-8000-000000000101','active',true),('10900000-0000-4000-8000-000000000102','active',true),
  ('10900000-0000-4000-8000-000000000103','active',true),('10900000-0000-4000-8000-000000000104','active',true),
  ('10900000-0000-4000-8000-000000000105','active',true),('10900000-0000-4000-8000-000000000106','active',true),
  ('10900000-0000-4000-8000-000000000107','active',true),('10900000-0000-4000-8000-000000000108','active',true),
  ('10900000-0000-4000-8000-000000000109','active',true);

do $$
declare
  legacy_id uuid:='10900000-0000-4000-8000-000000000101'; trial_id uuid:='10900000-0000-4000-8000-000000000102';
  unfunded_id uuid:='10900000-0000-4000-8000-000000000103'; funded_id uuid:='10900000-0000-4000-8000-000000000104';
  recovery_id uuid:='10900000-0000-4000-8000-000000000105'; poor_id uuid:='10900000-0000-4000-8000-000000000106';
  auth_poor_id uuid:='10900000-0000-4000-8000-000000000108'; capped_paid_id uuid:='10900000-0000-4000-8000-000000000109';
  reservation jsonb; auth_result jsonb; previous_balance numeric; pinned_hold numeric;
begin
  perform atum.set_owner_managed_dispatch_enabled(true,'0109 spending fixture enables dispatch');
  perform set_config('request.jwt.claim.sub',legacy_id::text,true);
  begin perform atum.reserve_owner_managed_alias('binh-minh'); raise exception 'disabled spending fell back to free allowance';
  exception when sqlstate '55000' then if SQLERRM<>'owner_managed_kill_switch' then raise; end if; end;
  update atum_private.proton_commercial_settings set spending_enabled=true;

  perform set_config('request.jwt.claim.sub',trial_id::text,true);
  reservation:=atum.reserve_owner_managed_alias('binh-minh');
  select held_protons into pinned_hold from atum_private.proton_usage_holds where reservation_id=(reservation->>'reservation_id')::uuid;
  if (select count(*) from atum_private.proton_trial_grants where user_id=trial_id)<>1
    or (select amount_protons from atum_private.proton_trial_grants where user_id=trial_id)<>10000
    or (select issued_microcredits from atum.owner_managed_grants where subject_id=trial_id)<>0 then
    raise exception 'enabled path did not issue one 10K trial and zero legacy allowance'; end if;
  if pinned_hold<>0 or (select usd_vnd_rate from atum_private.proton_usage_holds where reservation_id=(reservation->>'reservation_id')::uuid)<>27000
    or (select markup_bps from atum_private.proton_usage_holds where reservation_id=(reservation->>'reservation_id')::uuid)<>15000
    or atum_private.proton_charge(1000000,27000,15000)<>40500 then
    raise exception 'hold did not pin approved 40,500 Protons/USD'; end if;
  perform atum.reserve_owner_managed_alias('binh-minh'); -- independent queued turn has zero money hold
  if (select held_protons from atum_private.proton_usage_holds where reservation_id=(reservation->>'reservation_id')::uuid)<>pinned_hold then
    raise exception 'rejected second reservation changed first hold'; end if;
  perform atum.consume_owner_managed_dispatch_claim((reservation->>'claim_id')::uuid);
  auth_result:=atum.authorize_owner_managed_provider_call((reservation->>'reservation_id')::uuid,trial_id,50000);
  if (select held_protons from atum_private.proton_usage_holds where reservation_id=(reservation->>'reservation_id')::uuid)<=pinned_hold then
    raise exception 'authorization did not grow its hold'; end if;
  update atum_private.proton_commercial_settings set usd_vnd_rate=50000,ai_markup_bps=10000,pricing_version=2;
  perform atum.record_owner_managed_provider_usage((auth_result->>'attempt_id')::uuid,jsonb_build_object(
    'provider_request_id','trial-settle-one','provider_model','deepseek-v4-flash','prompt_tokens',1000,
    'prompt_cache_hit_tokens',0,'prompt_cache_miss_tokens',1000,'completion_tokens',100,'reasoning_tokens',0,'total_tokens',1100));
  previous_balance:=(select balance_protons from atum_private.proton_wallets where user_id=trial_id);
  perform atum.settle_owner_managed_provider_run((reservation->>'reservation_id')::uuid);
  if (select count(*) from atum_private.proton_spend_events where reservation_id=(reservation->>'reservation_id')::uuid)<>1
    or (select charge_protons from atum_private.proton_spend_events where reservation_id=(reservation->>'reservation_id')::uuid)<>atum_private.proton_charge(168,27000,15000)
    or (select balance_protons from atum_private.proton_wallets where user_id=trial_id)<>previous_balance-atum_private.proton_charge(168,27000,15000) then
    raise exception 'settlement did not debit once at its snapshot'; end if;
  perform atum.settle_owner_managed_provider_run((reservation->>'reservation_id')::uuid);
  if (select count(*) from atum_private.proton_spend_events where reservation_id=(reservation->>'reservation_id')::uuid)<>1
    or (select balance_protons from atum_private.proton_wallets where user_id=trial_id)<>previous_balance-atum_private.proton_charge(168,27000,15000) then
    raise exception 'replay appended or debited a second charge'; end if;

  perform set_config('request.jwt.claim.sub',unfunded_id::text,true);
  if (atum.owner_managed_access_state_for_alias('nguyet-thuc')->>'reason')<>'funding_required' then raise exception 'unfunded account reached Nguyệt Thực'; end if;
  insert into atum_private.proton_wallets(user_id,balance_protons,funded) values(funded_id,20000,true);
  perform set_config('request.jwt.claim.sub',funded_id::text,true);
  reservation:=atum.reserve_owner_managed_alias('nguyet-thuc');
  if not exists(select 1 from atum_private.proton_usage_holds where reservation_id=(reservation->>'reservation_id')::uuid) then raise exception 'funded Nguyệt Thực omitted hold'; end if;
  perform atum.consume_owner_managed_dispatch_claim((reservation->>'claim_id')::uuid);
  perform atum.authorize_owner_managed_provider_call((reservation->>'reservation_id')::uuid,funded_id,100);
  perform atum.mark_owner_managed_reconciliation((reservation->>'reservation_id')::uuid,'fixture unknown provider outcome');
  if atum_private.proton_held(funded_id)<=0 then raise exception 'unknown outcome released hold'; end if;
  perform atum.correct_owner_managed_reconciliation((reservation->>'reservation_id')::uuid,1000000,'fixture bounded correction');
  perform atum.correct_owner_managed_reconciliation((reservation->>'reservation_id')::uuid,1000000,'fixture bounded correction');
  if (select count(*) from atum_private.proton_spend_events where reservation_id=(reservation->>'reservation_id')::uuid)<>1
    or (select shortfall_protons from atum_private.proton_spend_events where reservation_id=(reservation->>'reservation_id')::uuid)<=0
    or atum_private.proton_held(funded_id)<>0 then raise exception 'correction was not once, bounded, and released'; end if;

  perform set_config('request.jwt.claim.sub',recovery_id::text,true);
  reservation:=atum.reserve_owner_managed_alias('binh-minh');
  perform atum.finalize_owner_managed_unbilled_reservation((reservation->>'reservation_id')::uuid,recovery_id,'fixture proof of zero provider attempts');
  if (select status from atum.owner_managed_reservations where id=(reservation->>'reservation_id')::uuid)<>'revoked'
    or atum_private.proton_held(recovery_id)<>0 or exists(select 1 from atum_private.proton_spend_events where reservation_id=(reservation->>'reservation_id')::uuid) then
    raise exception 'known unbilled reservation did not release'; end if;

  perform set_config('request.jwt.claim.sub',poor_id::text,true); perform atum.owner_managed_access_state_for_alias('binh-minh');
  update atum_private.proton_wallets set balance_protons=0 where user_id=poor_id;
  begin perform atum.reserve_owner_managed_alias('binh-minh'); raise exception 'empty wallet reached reservation'; exception when sqlstate '22023' then if SQLERRM<>'insufficient_protons' then raise; end if; end;
  if exists(select 1 from atum.owner_managed_reservations where subject_id=poor_id) or exists(select 1 from atum_private.proton_usage_holds where user_id=poor_id) then
    raise exception 'insufficient reserve left an orphan'; end if;

  perform set_config('request.jwt.claim.sub',auth_poor_id::text,true); reservation:=atum.reserve_owner_managed_alias('binh-minh');
  select held_protons into pinned_hold from atum_private.proton_usage_holds where reservation_id=(reservation->>'reservation_id')::uuid;
  update atum_private.proton_wallets set balance_protons=pinned_hold where user_id=auth_poor_id;
  perform atum.consume_owner_managed_dispatch_claim((reservation->>'claim_id')::uuid);
  begin perform atum.authorize_owner_managed_provider_call((reservation->>'reservation_id')::uuid,auth_poor_id,50000); raise exception 'underfunded authorization reached provider'; exception when sqlstate '22023' then if SQLERRM<>'insufficient_protons' then raise; end if; end;
  if exists(select 1 from atum.owner_managed_provider_attempts where reservation_id=(reservation->>'reservation_id')::uuid)
    or (select held_protons from atum_private.proton_usage_holds where reservation_id=(reservation->>'reservation_id')::uuid)<>pinned_hold then
    raise exception 'insufficient authorization appended attempt or changed hold'; end if;

  update atum.owner_managed_model_control set daily_new_grant_limit=1 where singleton;
  insert into atum_private.proton_wallets(user_id,balance_protons,funded) values(capped_paid_id,20000,true);
  perform set_config('request.jwt.claim.sub',capped_paid_id::text,true); reservation:=atum.reserve_owner_managed_alias('nguyet-thuc');
  if not(select dispatch_enabled from atum.owner_managed_model_control where singleton)
    or exists(select 1 from atum_private.proton_trial_grants where user_id=capped_paid_id)
    or not exists(select 1 from atum_private.proton_usage_holds where reservation_id=(reservation->>'reservation_id')::uuid) then
    raise exception 'trial cap disabled paid dispatch'; end if;
  update atum.owner_managed_model_control set daily_new_grant_limit=100 where singleton;
end;
$$;
do $$
declare owner_id uuid:='10900000-0000-4000-8000-000000000102';
  spend atum_private.proton_spend_events%rowtype; before_balance numeric; result jsonb;
begin
  select * into strict spend from atum_private.proton_spend_events where user_id=owner_id;
  select balance_protons into before_balance from atum_private.proton_wallets where user_id=owner_id;
  set local role service_role;
  result:=atum.refund_proton_spend(spend.reservation_id,'fixture support refund');
  perform atum.refund_proton_spend(spend.reservation_id,'fixture retry preserves first reason');
  reset role;
  if (result->>'amount_protons')::numeric<>spend.charge_protons
    or (select balance_protons from atum_private.proton_wallets where user_id=owner_id)<>before_balance+spend.charge_protons
    or (select funded from atum_private.proton_wallets where user_id=owner_id)
    or (select count(*) from atum_private.proton_spend_refunds where reservation_id=spend.reservation_id)<>1
    or (select reason from atum_private.proton_spend_refunds where reservation_id=spend.reservation_id)<>'fixture support refund'
    or (select to_jsonb(e) from atum_private.proton_spend_events e where reservation_id=spend.reservation_id)<>to_jsonb(spend) then
    raise exception 'refund did not restore only the actual debit once with original evidence';
  end if;
  perform atum.settle_owner_managed_provider_run(spend.reservation_id);
  if (select balance_protons from atum_private.proton_wallets where user_id=owner_id)<>before_balance+spend.charge_protons then
    raise exception 'settlement replay charged a refunded debit again'; end if;
  begin perform atum.refund_proton_spend(gen_random_uuid(),'fixture missing debit');
    raise exception 'refund minted without a debit'; exception when no_data_found then null; end;
  begin update atum_private.proton_spend_refunds set amount_protons=0 where reservation_id=spend.reservation_id;
    raise exception 'refund evidence was mutable'; exception when sqlstate '22023' then null; end;
end; $$;
do $$ begin
  set local role authenticated;
  begin perform 1 from atum_private.proton_trial_grants; raise exception 'authenticated read private grants'; exception when insufficient_privilege then null; end;
  begin insert into atum_private.proton_trial_grants(user_id,amount_protons,subsidy_microcredits) values('10900000-0000-4000-8000-000000000107',10000,1);
    raise exception 'authenticated inserted private grants'; exception when insufficient_privilege then null; end;
  begin perform atum.refund_proton_spend(gen_random_uuid(),'fixture unauthorized refund');
    raise exception 'authenticated could call refund'; exception when insufficient_privilege then null; end;
  begin perform 1 from atum_private.proton_spend_refunds;
    raise exception 'authenticated read refund evidence'; exception when insufficient_privilege then null; end;
end; $$;
reset role;
-- END PROTON SPENDING FIXTURE

-- The legacy checkout creation-recovery fixture (0110) moved to
-- supabase/archive-tests/legacy-desktop-checkout/0110_proton_creation_recovery.test.sql
-- when 0191 retired the legacy desktop checkout.

select pass('shared Proton spending fixture passed');
select * from finish();

rollback;
