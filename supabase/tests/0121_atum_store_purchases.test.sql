begin;
create extension if not exists pgtap with schema extensions;
select plan(67);

select has_table('atum_private', 'catalog_purchases', 'catalog purchases use a private ledger');
select has_table('atum_private', 'catalog_entitlements', 'catalog entitlements use a private ledger');
select has_table('atum_private', 'proton_catalog_debits', 'catalog debits use a private append-only ledger');
select has_table('atum_private', 'proton_catalog_refunds', 'catalog refunds use a private append-only ledger');
select ok(
  not has_table_privilege('service_role', 'atum_private.catalog_purchases', 'SELECT')
  and not has_table_privilege('service_role', 'atum_private.catalog_entitlements', 'SELECT')
  and not has_table_privilege('service_role', 'atum_private.proton_catalog_debits', 'SELECT')
  and not has_table_privilege('service_role', 'atum_private.proton_catalog_refunds', 'SELECT'),
  'service callers cannot read any purchase table directly');
select ok(
  not has_function_privilege('service_role', 'atum.desktop_store_catalog(uuid)', 'EXECUTE')
  and not has_function_privilege('service_role', 'atum.desktop_purchase_catalog_item(uuid,uuid,integer,uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('service_role', 'atum.desktop_catalog_entitlements(uuid)', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.refund_catalog_purchase(uuid,text)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum.desktop_store_catalog(uuid)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum.desktop_purchase_catalog_item(uuid,uuid,integer,uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum.desktop_catalog_entitlements(uuid)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum.refund_catalog_purchase(uuid,text)', 'EXECUTE'),
  'retired Store RPCs deny API roles while historical refund remains service-only (0202)');
select hasnt_function('atum', 'desktop_purchase_catalog_item',
  array['uuid','uuid','integer','uuid','bigint'],
  'the purchase RPC has no price parameter: a client can never name one');

insert into auth.users(id) values
  ('11a10000-0000-4000-8000-000000000001'),('11a10000-0000-4000-8000-000000000002'),
  ('11a10000-0000-4000-8000-000000000003'),('11a10000-0000-4000-8000-000000000004');
insert into atum.handles(user_id,handle,display_name,assistant_name,assistant_naming_state) values
  ('11a10000-0000-4000-8000-000000000001','store-free','Free Buyer','Helper','done'),
  ('11a10000-0000-4000-8000-000000000002','store-paid','Paid Buyer','Helper','done'),
  ('11a10000-0000-4000-8000-000000000003','store-held','Held Buyer','Helper','done'),
  ('11a10000-0000-4000-8000-000000000004','store-late','Late Buyer','Helper','done');
insert into atum.account_memberships(user_id,status,email_verified) values
  ('11a10000-0000-4000-8000-000000000001','active',true),('11a10000-0000-4000-8000-000000000002','active',true),
  ('11a10000-0000-4000-8000-000000000003','active',true),('11a10000-0000-4000-8000-000000000004','active',true);
-- The retained monetary/refund suite now names an employee for skill purchases.
insert into atum.assistants(id,owner_user_id,identity_id,display_name)
select id,id,id,'Store test employee' from auth.users where id::text like '11a10000-%';
create function pg_temp.purchase_catalog_item(buyer uuid, offer uuid, version integer, request uuid)
returns jsonb language sql as $$
 select atum.desktop_purchase_catalog_item(buyer,offer,version,request,
   case when (select kind from atum_private.catalog_offers where id=offer)='skill' then buyer else null end);
$$;
insert into atum_private.proton_wallets(user_id,balance_protons,funded) values
  ('11a10000-0000-4000-8000-000000000002',1000,true),
  ('11a10000-0000-4000-8000-000000000003',1000,true),
  ('11a10000-0000-4000-8000-000000000004',1000,true);

insert into atum_private.catalog_items(kind,id,title,summary,detail,glyph,accent,source,featured,sort_order,state,updated_reason)
values('pet','bundled/mocha',
  '{"vi":"Thú cưng Mocha","en":"Mocha the pet"}',
  '{"vi":"Một người bạn nhỏ trên màn hình","en":"A small companion on your screen"}',
  '{"description":{"vi":"Mocha sống trong Atum.","en":"Mocha lives in Atum."},"try_prompt":{"vi":"Chào Mocha.","en":"Say hi to Mocha."},"needs":[]}',
  '🐾','var(--atum-pet-mocha)','{"type":"bundled","slug":"mocha"}',false,30,'listed','pgtap_0121_fixture');
with offer as (
  insert into atum_private.catalog_offers(kind,item_id,price_protons,version,active,updated_reason)
  values('pet','bundled/mocha',500,1,true,'pgtap_0121_fixture') returning id, version, price_protons
)
insert into atum_private.catalog_offer_versions(offer_id,version,price_protons)
select id, version, price_protons from offer;
create temporary table paid_offer as
  select id, version from atum_private.catalog_offers where kind = 'pet' and item_id = 'bundled/mocha' and active;
create temporary table free_offer as
  select id, version from atum_private.catalog_offers
  where kind = 'skill' and item_id = 'official/creative/pixel-art' and active;

create temporary table snap as
  select atum.desktop_store_catalog('11a10000-0000-4000-8000-000000000002') as result;
-- "Every listed item" is compared against what the catalog actually holds,
-- not a literal: a hardcoded count encodes "every" only while the fixture
-- never changes, and any publish (or the race harness's own fixtures) then
-- fails a test about a projection that is working correctly.
select is((select jsonb_array_length(result->'items') from snap),
  (select count(*)::integer from atum_private.catalog_items where state = 'listed'),
  'the catalog snapshot returns every listed item');
select cmp_ok((select jsonb_array_length(result->'items') from snap), '>=', 8,
  'and the seeded catalog is really there — an empty catalog cannot pass the line above');
-- `balance_protons` is numeric(30,10) since 0109, so the wire value carries its
-- scale (`1000.0000000000`) exactly as the shipped `desktop_proton_wallet`
-- projection already emits it. Compare as a number, not as rendered text.
select is((select (result->>'available_protons')::numeric from snap), 1000::numeric,
  'the snapshot computes available as balance minus held');
select is((select e->'offer'->>'price_protons'
  from jsonb_array_elements((select result->'items' from snap)) e
  where e->>'id' = 'official/creative/pixel-art'), '0',
  'each listed item carries its single active offer');

create temporary table buy_free as
  select pg_temp.purchase_catalog_item('11a10000-0000-4000-8000-000000000001',
    (select id from free_offer), (select version from free_offer),
    '11a10000-0000-4000-8000-00000000aa01') as result;
select is((select result->>'outcome' from buy_free), 'completed', 'a free acquisition completes');
select is((select result->'purchase'->>'amount_protons' from buy_free), '0',
  'the free purchase snapshots a zero amount');
select is((select count(*) from atum_private.proton_catalog_debits d
  where d.user_id = '11a10000-0000-4000-8000-000000000001'), 0::bigint,
  'a free acquisition writes no debit');
select is((select count(*) from atum_private.catalog_entitlements e
  where e.user_id = '11a10000-0000-4000-8000-000000000001' and e.item_id = 'official/creative/pixel-art'
    and e.state = 'active'), 1::bigint,
  'a free acquisition still writes an active entitlement');

create temporary table buy_replay as
  select pg_temp.purchase_catalog_item('11a10000-0000-4000-8000-000000000001',
    (select id from free_offer), (select version from free_offer),
    '11a10000-0000-4000-8000-00000000aa01') as result;
select is((select buy_replay.result->'purchase'->>'id' from buy_replay),
  (select buy_free.result->'purchase'->>'id' from buy_free),
  'the same key and offer returns the same purchase');
select throws_ok($q$select pg_temp.purchase_catalog_item('11a10000-0000-4000-8000-000000000001',
  (select id from paid_offer), 1, '11a10000-0000-4000-8000-00000000aa01')$q$,
  '22023', 'idempotency_conflict', 'a different offer under one key conflicts');

create temporary table buy_again as
  select pg_temp.purchase_catalog_item('11a10000-0000-4000-8000-000000000001',
    (select id from free_offer), (select version from free_offer),
    '11a10000-0000-4000-8000-00000000aa02') as result;
select ok((select result->>'outcome' = 'already_owned'
  and jsonb_typeof(result->'purchase') = 'null' from buy_again),
  'a repeat acquisition under a new key returns already_owned with no purchase');
-- Sequential calls inside ONE transaction: this assertion cannot observe a
-- lock (mutants without the wallet lock pass it). The real two-session race
-- is scripts/store-race-check.mjs (pnpm test:store-race), scenario 4.
select is((select count(*) from atum_private.catalog_entitlements e
  where e.user_id = '11a10000-0000-4000-8000-000000000001' and e.item_id = 'official/creative/pixel-art'),
  1::bigint, 'a second sequential free acquisition of one item still yields one entitlement');

-- The commercial switch gates paid debits only (review finding): spending is
-- disabled by default, so a paid purchase is refused while the free
-- acquisitions above succeeded.
-- Since 0152 the refusal is recorded as the key's answer (R5) instead of raised.
select is(pg_temp.purchase_catalog_item('11a10000-0000-4000-8000-000000000002',
  (select id from paid_offer), 1, '11a10000-0000-4000-8000-00000000bb00'),
  '{"outcome":"refused","reason":"feature_unavailable"}'::jsonb,
  'a paid purchase is refused while spending is disabled');
select is((select count(*) from atum_private.catalog_purchases p
  where p.user_id = '11a10000-0000-4000-8000-000000000002'), 0::bigint,
  'a spending-disabled refusal writes no purchase');

-- Open the commercial switch for the remaining paid scenarios. Pre-existing
-- trial grants keep ensure_proton_wallet from topping up the fixture wallets.
update atum_private.proton_commercial_settings set spending_enabled = true;
insert into atum_private.proton_trial_grants(user_id,amount_protons,subsidy_microcredits) values
  ('11a10000-0000-4000-8000-000000000002',10000,1),
  ('11a10000-0000-4000-8000-000000000003',10000,1),
  ('11a10000-0000-4000-8000-000000000004',10000,1);

create temporary table buy_paid as
  select pg_temp.purchase_catalog_item('11a10000-0000-4000-8000-000000000002',
    (select id from paid_offer), (select version from paid_offer),
    '11a10000-0000-4000-8000-00000000bb01') as result;
select is((select result->>'outcome' from buy_paid), 'completed', 'a funded paid purchase completes');
select is((select balance_protons from atum_private.proton_wallets
  where user_id = '11a10000-0000-4000-8000-000000000002'), 500::numeric,
  'the paid purchase debits the wallet exactly once');
select ok(exists(select 1 from atum_private.proton_catalog_debits d
  where d.purchase_id = (select (result->'purchase'->>'id')::uuid from buy_paid) and d.amount_protons = 500),
  'the paid purchase appends its exact debit');

create temporary table buy_stale as
  select pg_temp.purchase_catalog_item('11a10000-0000-4000-8000-000000000003',
    (select id from paid_offer), 99, '11a10000-0000-4000-8000-00000000cc01') as result;
select ok((select result->>'outcome' = 'offer_changed'
  and result->'offer'->>'version' = '1' from buy_stale),
  'a stale confirmed version returns offer_changed with the active offer');
select is((select count(*) from atum_private.catalog_purchases p
  where p.user_id = '11a10000-0000-4000-8000-000000000003'), 0::bigint,
  'offer_changed debits nothing');

update atum_private.catalog_items set state = 'delisted' where kind = 'pet' and id = 'bundled/mocha';
select is(pg_temp.purchase_catalog_item('11a10000-0000-4000-8000-000000000004',
  (select id from paid_offer), 1, '11a10000-0000-4000-8000-00000000dd02'),
  '{"outcome":"refused","reason":"offer_unavailable"}'::jsonb, 'a delisted item cannot be bought');
update atum_private.catalog_items set state = 'listed' where kind = 'pet' and id = 'bundled/mocha';
update atum_private.catalog_offers set active = false where id = (select id from paid_offer);
select is(pg_temp.purchase_catalog_item('11a10000-0000-4000-8000-000000000004',
  (select id from paid_offer), 1, '11a10000-0000-4000-8000-00000000dd03'),
  '{"outcome":"refused","reason":"offer_unavailable"}'::jsonb, 'an inactive offer cannot be bought');
update atum_private.catalog_offers set active = true where id = (select id from paid_offer);

insert into atum.owner_managed_grants(subject_id,issued_microcredits)
  values('11a10000-0000-4000-8000-000000000003',5000000);
insert into atum.owner_managed_reservations(id,grant_id,subject_id,status,quoted_microcredits,
  access_alias,alias_version,provider,provider_model,provider_price_book_version,
  rate_cache_hit_100_picodollars,rate_cache_miss_100_picodollars,rate_output_100_picodollars,
  max_aggregate_input_tokens,max_aggregate_output_tokens,max_provider_calls,max_aggregate_request_bytes,expires_at)
values('11a10000-0000-4000-8000-00000000cc01',
  (select id from atum.owner_managed_grants where subject_id = '11a10000-0000-4000-8000-000000000003'),
  '11a10000-0000-4000-8000-000000000003','reserved',1000,
  'binh-minh','pgtap-0121-fixture','deepseek','deepseek-v4-flash','pgtap-0121-fixture',
  28,1400,2800,500000,8192,5,400000,now()+interval '5 minutes');
insert into atum_private.proton_usage_holds(reservation_id,user_id,usd_vnd_rate,markup_bps,pricing_version,held_protons)
  values('11a10000-0000-4000-8000-00000000cc01','11a10000-0000-4000-8000-000000000003',27000,15000,1,700);
select is(pg_temp.purchase_catalog_item('11a10000-0000-4000-8000-000000000003',
  (select id from paid_offer), 1, '11a10000-0000-4000-8000-00000000cc02'),
  '{"outcome":"refused","reason":"insufficient_protons"}'::jsonb,
  'a metered hold makes available below the price even though the balance covers it');
select is((select count(*) from atum_private.proton_catalog_debits d
  where d.user_id = '11a10000-0000-4000-8000-000000000003'), 0::bigint,
  'insufficient funds leaves no debit');

create temporary table buy_paid_two as
  select pg_temp.purchase_catalog_item('11a10000-0000-4000-8000-000000000004',
    (select id from paid_offer), (select version from paid_offer),
    '11a10000-0000-4000-8000-00000000dd01') as result;

create temporary table refund_one as
  select atum.refund_catalog_purchase(
    (select (result->'purchase'->>'id')::uuid from buy_paid),
    'pgtap 0121 support refund') as result;
select is((select result->>'status' from refund_one), 'refunded', 'the refund completes');
select is((select e.state from atum_private.catalog_entitlements e
  where e.user_id = '11a10000-0000-4000-8000-000000000002' and e.item_id = 'bundled/mocha'), 'revoked',
  'a refund revokes the entitlement');
select is((select balance_protons from atum_private.proton_wallets
  where user_id = '11a10000-0000-4000-8000-000000000002'), 1000::numeric,
  'a refund credits the wallet by the debit amount');
select throws_ok($q$select atum.refund_catalog_purchase(
  (select (result->'purchase'->>'id')::uuid from buy_paid), 'pgtap 0121 second refund')$q$,
  '22023', 'already_refunded', 'a second refund is refused');

select throws_ok($q$insert into atum_private.proton_catalog_refunds(purchase_id,user_id,amount_protons,reason)
  values((select (result->'purchase'->>'id')::uuid from buy_paid_two),
    '11a10000-0000-4000-8000-000000000004', 499, 'pgtap 0121 mismatched refund')$q$,
  '22023', 'refund_debit_mismatch', 'a refund can never carry an amount different from its debit');
select throws_ok($$update atum_private.proton_catalog_debits set amount_protons = 0$$,
  '22023', 'action_evidence_is_append_only', 'catalog debits are append-only');
select throws_ok($q$insert into atum_private.catalog_entitlements(user_id,kind,item_id,purchase_id,state,assistant_id)
  values('11a10000-0000-4000-8000-000000000001','skill','official/creative/pixel-art',
    (select (result->'purchase'->>'id')::uuid from buy_free), 'active','11a10000-0000-4000-8000-000000000001')$q$,
  '23505', 'duplicate key value violates unique constraint "catalog_entitlements_scope_key"',
  'the account/agent/item scope is the ownership invariant');

select is((atum.desktop_catalog_entitlements('11a10000-0000-4000-8000-000000000002'))->>'account_id',
  '11a10000-0000-4000-8000-000000000002', 'the entitlements projection is bound to the account');
select is((select e->>'state' from jsonb_array_elements(
  atum.desktop_catalog_entitlements('11a10000-0000-4000-8000-000000000002')->'entitlements') e),
  'revoked', 'the entitlements projection reports the revoked state');

-- catalog_owned: every catalog item in every state, each with the install
-- identifier the gateway matches on and all of its claimed hashes (B5).
insert into atum_private.catalog_item_hashes(sha256,kind,item_id)
  values(repeat('c',64),'pet','bundled/mocha');
update atum_private.catalog_items set state = 'delisted'
  where kind = 'skill' and id = 'official/finance/stocks';
select is((select count(*) from jsonb_array_elements(
  atum.desktop_catalog_entitlements('11a10000-0000-4000-8000-000000000002')->'catalog_owned')),
  (select count(*) from atum_private.catalog_items),
  'catalog_owned carries every catalog item, listed and delisted alike');
select cmp_ok((select count(*) from atum_private.catalog_items where state = 'delisted'), '>=', 1::bigint,
  'and a delisted item is among them — the line above is not vacuous');
select ok(exists(select 1 from jsonb_array_elements(
    atum.desktop_catalog_entitlements('11a10000-0000-4000-8000-000000000002')->'catalog_owned') e
  where e->>'kind' = 'skill' and e->>'id' = 'official/finance/stocks'),
  'a delisted item stays in the signed catalog-owned set (delisting never revokes)');
select is((select e->>'identifier' from jsonb_array_elements(
    atum.desktop_catalog_entitlements('11a10000-0000-4000-8000-000000000002')->'catalog_owned') e
  where e->>'kind' = 'pet' and e->>'id' = 'bundled/mocha'), 'mocha',
  'a pet entry carries its install slug as identifier');
select is((select e->>'identifier' from jsonb_array_elements(
    atum.desktop_catalog_entitlements('11a10000-0000-4000-8000-000000000002')->'catalog_owned') e
  where e->>'id' = 'official/creative/pixel-art'), 'official/creative/pixel-art',
  'a skill entry carries its hub identifier');
select is((select e->'hashes' from jsonb_array_elements(
    atum.desktop_catalog_entitlements('11a10000-0000-4000-8000-000000000002')->'catalog_owned') e
  where e->>'id' = 'bundled/mocha'), jsonb_build_array(repeat('c',64)),
  'a catalog-owned entry carries every claimed hash');

-- Re-acquisition after a refund (review B7): buy again, debit once more, and
-- the revoked entitlement reactivates against the new purchase.
create temporary table rebuy_after_refund as
  select pg_temp.purchase_catalog_item('11a10000-0000-4000-8000-000000000002',
    (select id from paid_offer), (select version from paid_offer),
    '11a10000-0000-4000-8000-00000000bb02') as result;
select is((select result->>'outcome' from rebuy_after_refund), 'completed',
  'a refunded item can be bought again');
select is((select balance_protons from atum_private.proton_wallets
  where user_id = '11a10000-0000-4000-8000-000000000002'), 500::numeric,
  'the re-acquisition debits the wallet once more');
select ok((select e.state = 'active'
    and e.purchase_id = (select (result->'purchase'->>'id')::uuid from rebuy_after_refund)
    and e.revoked_at is null
  from atum_private.catalog_entitlements e
  where e.user_id = '11a10000-0000-4000-8000-000000000002' and e.item_id = 'bundled/mocha'),
  'the entitlement is active again and points at the new purchase');
select is((select e->>'state' from jsonb_array_elements(
  atum.desktop_catalog_entitlements('11a10000-0000-4000-8000-000000000002')->'entitlements') e),
  'active', 'the entitlements projection reports the reactivated state');

-- A free purchase refund revokes ownership without ledger rows, and refund-
-- once holds for it too: the purchase row lock serializes concurrent refunds.
create temporary table refund_free as
  select atum.refund_catalog_purchase(
    (select (result->'purchase'->>'id')::uuid from buy_free),
    'pgtap 0121 free refund') as result;
select is((select result->>'status' from refund_free), 'refunded',
  'a free purchase refund completes without ledger rows');
select is((select count(*) from atum_private.proton_catalog_refunds r
  where r.purchase_id = (select (result->'purchase'->>'id')::uuid from buy_free)), 0::bigint,
  'a free refund writes no refund ledger row');
select is((select e.state from atum_private.catalog_entitlements e
  where e.user_id = '11a10000-0000-4000-8000-000000000001' and e.item_id = 'official/creative/pixel-art'),
  'revoked', 'a free refund revokes the entitlement');
select throws_ok($q$select atum.refund_catalog_purchase(
  (select (result->'purchase'->>'id')::uuid from buy_free), 'pgtap 0121 free second refund')$q$,
  '22023', 'already_refunded', 'a second refund of a free purchase is refused');

-- Two SEQUENTIAL purchases of one offer by one buyer under different keys,
-- inside one transaction: the second sees the committed entitlement and
-- returns already_owned. Sequential calls cannot observe the wallet lock —
-- mutants without it pass these assertions. The real two-session race is
-- scripts/store-race-check.mjs (pnpm test:store-race), scenario 1.
create temporary table buy_paid_two_repeat as
  select pg_temp.purchase_catalog_item('11a10000-0000-4000-8000-000000000004',
    (select id from paid_offer), (select version from paid_offer),
    '11a10000-0000-4000-8000-00000000dd04') as result;
select ok((select result->>'outcome' = 'already_owned'
  and jsonb_typeof(result->'purchase') = 'null' from buy_paid_two_repeat),
  'a second sequential purchase of one offer returns already_owned');
select is((select count(*) from atum_private.proton_catalog_debits d
  where d.user_id = '11a10000-0000-4000-8000-000000000004'), 1::bigint,
  'a second sequential purchase of one offer still leaves exactly one debit');

select throws_ok($q$insert into atum_private.proton_catalog_refunds(purchase_id,user_id,amount_protons,reason)
  values((select (result->'purchase'->>'id')::uuid from buy_paid_two),
    '11a10000-0000-4000-8000-000000000001', 500, 'pgtap 0121 wrong-user refund')$q$,
  '22023', 'refund_debit_mismatch', 'a refund can never carry a user different from its debit');

-- 0122: the owner-bound purchase lookup and the publisher's state read.
select ok(
  has_function_privilege('service_role', 'atum.desktop_catalog_purchase(uuid,uuid)', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.store_catalog_publication_state()', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum.desktop_catalog_purchase(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum.store_catalog_publication_state()', 'EXECUTE'),
  'the purchase lookup and publication state reads are service-only');

create temporary table lookup_one as
  select atum.desktop_catalog_purchase('11a10000-0000-4000-8000-000000000004',
    (select (result->'purchase'->>'id')::uuid from buy_paid_two)) as result;
select is((select result->'purchase'->>'id' from lookup_one),
  (select result->'purchase'->>'id' from buy_paid_two),
  'the owner-bound lookup returns the purchase');
select is((select result->'entitlement'->>'state' from lookup_one), 'active',
  'the lookup carries the purchase entitlement');
select throws_ok($q$select atum.desktop_catalog_purchase('11a10000-0000-4000-8000-000000000001',
  (select (result->'purchase'->>'id')::uuid from buy_paid_two))$q$,
  'P0002', 'not_found', 'another owner cannot look up the purchase');
select throws_ok($q$select atum.desktop_catalog_purchase('11a10000-0000-4000-8000-000000000001',
  '11a10000-0000-4000-8000-00000000ffff')$q$,
  'P0002', 'not_found', 'an unknown purchase id is not_found');

select ok(atum.store_catalog_publication_state()->'head' = 'null'::jsonb,
  'the publication state reports no head before any publish');
select is((select pg_catalog.jsonb_array_length(atum.store_catalog_publication_state()->'items')),
  (select count(*)::integer from atum_private.catalog_items),
  'the publication state returns every catalog item');
select is((select o->>'price_protons' from pg_catalog.jsonb_array_elements(
  atum.store_catalog_publication_state()->'offers') o
  where o->>'item_id' = 'bundled/mocha'), '500',
  'the publication state returns the live offer rows');

-- Debit and entitlement roll back together under an injected failure: a
-- trigger raises at the entitlement insert, after the purchase row and the
-- debit were written inside the same transaction. Price 300 equals user 3's
-- held-reduced available exactly, so the flow reaches the entitlement write.
insert into atum_private.catalog_items(kind,id,title,summary,detail,glyph,accent,source,featured,sort_order,state,updated_reason)
values('pet','bundled/sola',
  '{"vi":"Thú cưng Sola","en":"Sola the pet"}',
  '{"vi":"Một người bạn nhỏ trên màn hình","en":"A small companion on your screen"}',
  '{"description":{"vi":"Sola sống trong Atum.","en":"Sola lives in Atum."},"try_prompt":{"vi":"Chào Sola.","en":"Say hi to Sola."},"needs":[]}',
  '☀️','var(--atum-pet-sola)','{"type":"bundled","slug":"sola"}',false,31,'listed','pgtap_0121_fixture');
with offer as (
  insert into atum_private.catalog_offers(kind,item_id,price_protons,version,active,updated_reason)
  values('pet','bundled/sola',300,1,true,'pgtap_0121_fixture') returning id, version
)
insert into atum_private.catalog_offer_versions(offer_id,version,price_protons)
select id, version, 300 from offer;
create temporary table sola_offer as
  select id, version from atum_private.catalog_offers where kind = 'pet' and item_id = 'bundled/sola' and active;
create function pg_temp.fail_entitlement_insert() returns trigger language plpgsql as $t$
begin raise exception 'injected_failure'; end; $t$;
create trigger pgtap_injected_failure before insert on atum_private.catalog_entitlements
  for each row execute function pg_temp.fail_entitlement_insert();
do $$ begin
  perform atum.desktop_purchase_catalog_item('11a10000-0000-4000-8000-000000000003',
    (select id from sola_offer), (select version from sola_offer),
    '11a10000-0000-4000-8000-00000000cc03');
exception when others then null; end $$;
drop trigger pgtap_injected_failure on atum_private.catalog_entitlements;
select is((select count(*) from atum_private.catalog_purchases p
  where p.user_id = '11a10000-0000-4000-8000-000000000003'
    and p.idempotency_key = '11a10000-0000-4000-8000-00000000cc03'), 0::bigint,
  'an injected failure leaves no purchase row');
select is((select count(*) from atum_private.proton_catalog_debits d
  where d.user_id = '11a10000-0000-4000-8000-000000000003'), 0::bigint,
  'the debit rolls back with the entitlement');
select is((select balance_protons from atum_private.proton_wallets
  where user_id = '11a10000-0000-4000-8000-000000000003'), 1000::numeric,
  'the wallet is untouched by the rolled-back purchase');

select * from finish();
rollback;
