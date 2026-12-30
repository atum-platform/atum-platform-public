\set ON_ERROR_STOP on
-- 0522: the live balance. The wallet stays exact ledger truth; the two added keys
-- report what managed inference has spent but not yet billed, and what is left
-- after it. Amounts are integer micro-Protons, converted from micro-USD at the
-- commercial rate the wallet already quotes (27,000 x 15,000 bps = 40,500/USD).
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
select has_column('atum_private','hermes_usage_keys','observed_micro_usd','the poll caches the usage it read');
select has_column('atum_private','hermes_usage_keys','observed_at','the poll timestamps the observation');
select has_function('atum_private','hermes_unbilled_micro_protons',array['uuid'],'unbilled projection exists');
select ok(not has_function_privilege('authenticated','atum_private.hermes_unbilled_micro_protons(uuid)','EXECUTE')
  and not has_function_privilege('anon','atum_private.hermes_unbilled_micro_protons(uuid)','EXECUTE'),'the projection is not a client grant');
select ok(has_function_privilege('service_role','atum.matrix_wallet(uuid)','EXECUTE'),'the wallet RPC keeps its grant');

select set_config('l.owner',atum.matrix_resolve_principal('https://live-balance.invalid','OWNER')->>'principal',true);
select set_config('l.other',atum.matrix_resolve_principal('https://live-balance.invalid','OTHER')->>'principal',true);
select ledger.topup(current_setting('l.owner')::uuid,10000000000::bigint,'live-balance','live-balance');

-- An enrolled key without a poll makes the live balance unavailable.
insert into atum_private.hermes_usage_keys(key_hash,payer,agent,audience_type,audience_scope_id,state,purpose)
values (repeat('a',64),current_setting('l.owner')::uuid,current_setting('l.owner')::uuid,'owner',
  current_setting('l.owner')::uuid,jsonb_build_object('settled',100000,'final',false,'desired_rev',0),'chat');
select is(atum_private.hermes_unbilled_micro_protons(current_setting('l.owner')::uuid),null::bigint,
  'a key nobody has read yet makes unbilled usage unavailable');

-- $0.25 observed against a $0.10 watermark is 15 cents of unbilled usage.
update atum_private.hermes_usage_keys set observed_micro_usd=250000, observed_at=statement_timestamp() where key_hash=repeat('a',64);
select is(atum_private.hermes_unbilled_micro_protons(current_setting('l.owner')::uuid),6075000000::bigint,
  'unbilled usage converts at 40,500 Protons per USD');

-- A provider counter that decreased is a stop, never a negative balance.
update atum_private.hermes_usage_keys set observed_micro_usd=50000 where key_hash=repeat('a',64);
select is(atum_private.hermes_unbilled_micro_protons(current_setting('l.owner')::uuid),0::bigint,
  'an observation below the watermark never goes negative');
update atum_private.hermes_usage_keys set observed_micro_usd=250000 where key_hash=repeat('a',64);

-- A video key shares the payer and adds to the same burn.
insert into atum_private.hermes_usage_keys(key_hash,payer,agent,audience_type,audience_scope_id,state,purpose)
values (repeat('b',64),current_setting('l.owner')::uuid,current_setting('l.owner')::uuid,'owner',
  current_setting('l.owner')::uuid,jsonb_build_object('settled',0,'final',false,'desired_rev',0),'video');
update atum_private.hermes_usage_keys set observed_micro_usd=50000, observed_at=statement_timestamp() where key_hash=repeat('b',64);
select is(atum_private.hermes_unbilled_micro_protons(current_setting('l.owner')::uuid),8100000000::bigint,
  'both live keys of the payer contribute');
select is(atum_private.hermes_unbilled_micro_protons(current_setting('l.other')::uuid),0::bigint,
  'another payer sees none of it');

-- Even one stale sibling makes the whole projection unavailable.
update atum_private.hermes_usage_keys set observed_at=statement_timestamp()-interval '121 seconds'
  where key_hash=repeat('b',64);
select ok(w->'unbilled_micro_protons' = 'null'::jsonb and w->'spendable_micro_protons' = 'null'::jsonb,
    'a stale sibling nulls both live keys')
  from atum.matrix_wallet(current_setting('l.owner')::uuid) w;
select is((atum.matrix_wallet(current_setting('l.owner')::uuid)->'balances'->>'available')::bigint,10000000000::bigint,
  'a stale observation leaves the ledger balance available');

-- Retired keys are final-settled; the poll's last reading is not a second charge.
update atum_private.hermes_usage_keys
  set state=jsonb_set(state,'{final}','true'), observed_micro_usd=900000 where key_hash=repeat('b',64);
select is(atum_private.hermes_unbilled_micro_protons(current_setting('l.owner')::uuid),6075000000::bigint,
  'a final key contributes nothing');

-- The wallet: balances keep their exact ledger meaning, spendable is the remainder.
select is((atum.matrix_wallet(current_setting('l.owner')::uuid)->'balances'->>'available')::bigint,10000000000::bigint,
  'balances.available stays the ledger wallet');
select is((atum.matrix_wallet(current_setting('l.owner')::uuid)->>'unbilled_micro_protons')::bigint,6075000000::bigint,
  'the wallet reports the unbilled burn');
select is((atum.matrix_wallet(current_setting('l.owner')::uuid)->>'spendable_micro_protons')::bigint,3925000000::bigint,
  'spendable is the wallet less the burn');
select is((select (w->'balances'->>'paid')::bigint+(w->'balances'->>'earned')::bigint+(w->'balances'->>'promo')::bigint
    from atum.matrix_wallet(current_setting('l.owner')::uuid) w),
  (atum.matrix_wallet(current_setting('l.owner')::uuid)->'balances'->>'available')::bigint,
  'available = paid + earned + promo, unchanged for shipped decoders');
select ok(atum.matrix_wallet(current_setting('l.owner')::uuid) ?& array['unit','balances','allowance','checkout_open'],
  'the 0151 keys are all still present');

-- A burn larger than the wallet cannot project negative spending power.
update atum_private.hermes_usage_keys set observed_micro_usd=1000000 where key_hash=repeat('a',64);
select is((atum.matrix_wallet(current_setting('l.owner')::uuid)->>'spendable_micro_protons')::bigint,0::bigint,
  'spendable never goes negative');
update atum_private.hermes_usage_keys set observed_micro_usd=250000 where key_hash=repeat('a',64);

select throws_ok($$select atum.matrix_wallet('52000000-0000-4000-8000-00000000dead'::uuid)$$,'P0001','matrix_denied',
  'a non-principal reads no wallet');
select * from finish();
rollback;
