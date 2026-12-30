\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

select set_config('w.owner',atum.matrix_resolve_principal('https://statement.invalid','PERSON')->>'principal',true);
select set_config('w.other',atum.matrix_resolve_principal('https://statement.invalid','OTHER')->>'principal',true);

-- The first charge crosses the promotional/paid boundary. Retrying the same
-- operation must never add a second line. Everything shares transaction time.
do $$
declare
  person uuid:=current_setting('w.owner')::uuid;
  grant_op uuid; h uuid; k text;
begin
  perform ledger.topup(person,100000000,'private-bank-reference','0631:paid');
  grant_op:=(ledger.grant_promo(person,8000000,'private-grant','0631:grant')->>'operation')::uuid;
  perform ledger.claw_back(grant_op,3000000,'test adjustment','test operator','0631:adjust');
  perform ledger.charge(person,7000000,'usage_model',repeat('a',64),'0631:model');
  perform ledger.charge(person,7000000,'usage_model',repeat('a',64),'0631:model');
  foreach k in array array['usage_storage','usage_email','usage_embedding','usage_pet'] loop
    perform ledger.charge(person,1000000,k,'internal-'||k,'0631:'||k);
  end loop;
  h:=(ledger.hold(person,8000000,'usage','0631:hold')->>'hold')::uuid;
  perform ledger.settle_usage(h,6000000,'0631:settled');
  perform ledger.hold(person,2000000,'usage','0631:pending');
end $$;

create temp table statement_rows on commit drop as
  select value entry from jsonb_array_elements(atum.matrix_wallet_history(current_setting('w.owner')::uuid,100,null,null));
select is((select count(*) from statement_rows),10::bigint,'one event per operation or hold');
select is((select count(*) from statement_rows where entry->>'kind'='usage' and entry->>'status'='charged'
  and entry->'closed_at'='null'::jsonb),5::bigint,'all five direct charge types appear once without a hold');
select is((select count(*) from statement_rows where entry->>'amount'='-7000000'),1::bigint,
  'one debit for the multi-bucket retry');
select is((select count(*) from statement_rows where entry->>'amount'='-3000000' and entry->>'kind'='reversal'),
  1::bigint,'a clawback reduces the balance');
select is((select count(*) from statement_rows where entry->>'amount'='-6000000' and entry->>'closed_at' is not null),
  1::bigint,'settled usage is represented only by its hold');
select ok((select bool_and(entry->'reference'='null'::jsonb) from statement_rows
  where entry->>'kind' in ('usage','reversal')),
  'no provider or clawback reference is returned');
select is((select sum((entry->>'amount')::bigint)::bigint from statement_rows),
  (ledger._balances(current_setting('w.owner')::uuid)->>'available')::bigint,
  'the full statement reconciles including the open hold');
select is(atum.matrix_wallet_history(current_setting('w.other')::uuid,100,null,null),'[]'::jsonb,
  'the second principal sees none of the activity');

with recursive pages as (
  select 1 n,atum.matrix_wallet_history(current_setting('w.owner')::uuid,2,null,null) page
  union all
  select n+1,atum.matrix_wallet_history(current_setting('w.owner')::uuid,2,
    (page->1->>'at')::timestamptz,(page->1->>'id')::uuid)
  from pages where jsonb_array_length(page)=2 and n<7
)
select is((select jsonb_agg(item order by n,pos) from pages,
  lateral jsonb_array_elements(page) with ordinality e(item,pos)),
  atum.matrix_wallet_history(current_setting('w.owner')::uuid,100,null,null),
  'ties page in the exact same order with no duplicates or gaps');
select * from finish();
rollback;
