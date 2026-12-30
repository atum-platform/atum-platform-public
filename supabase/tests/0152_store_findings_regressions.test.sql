begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(43);

-- The old Atum Store's review findings, replayed against today's commerce code
-- (public launch G2-17·CM). Sources, on atum-app atum-main: docs/reviews/
-- 2026-09-10-atum-store-codex.md (plan review B1-B7), 2026-09-11-atum-store-
-- implementation-review.md (B1-B10 and its must-fix list), 2026-09-12-atum-store-
-- rereview.md (R1-R6). The map of every finding to its code, test or reason is
-- docs/reviews/2026-09-29-cm-g2-17-store-findings-map.md. Findings already guarded by
-- an earlier test file are not repeated here; the map names those files.

insert into auth.users(id) values
  ('15200000-0000-4000-8000-000000000001'),('15200000-0000-4000-8000-000000000002'),
  ('15200000-0000-4000-8000-000000000003'),('15200000-0000-4000-8000-000000000004'),
  ('15200000-0000-4000-8000-000000000005');
insert into atum.handles(user_id,handle,display_name,assistant_name,assistant_naming_state) values
  ('15200000-0000-4000-8000-000000000001','r5-switch','Switch Buyer','Helper','done'),
  ('15200000-0000-4000-8000-000000000002','r5-funds','Funds Buyer','Helper','done'),
  ('15200000-0000-4000-8000-000000000003','r5-listing','Listing Buyer','Helper','done'),
  ('15200000-0000-4000-8000-000000000004','intent-a','Intent A','Helper','done'),
  ('15200000-0000-4000-8000-000000000005','intent-b','Intent B','Helper','done');
insert into atum.account_memberships(user_id,status,email_verified)
  select id,'active',true from auth.users where id::text like '15200000-%';
insert into atum_private.proton_wallets(user_id,balance_protons,funded) values
  ('15200000-0000-4000-8000-000000000001',1000,true),('15200000-0000-4000-8000-000000000002',100,true),
  ('15200000-0000-4000-8000-000000000003',1000,true),('15200000-0000-4000-8000-000000000004',1000,true),
  ('15200000-0000-4000-8000-000000000005',1000,true);
-- Existing trial grants keep ensure_proton_wallet from topping the fixtures up.
insert into atum_private.proton_trial_grants(user_id,amount_protons,subsidy_microcredits)
  select id,10000,1 from auth.users where id::text like '15200000-%';

insert into atum_private.catalog_items(kind,id,title,summary,detail,glyph,accent,source,featured,sort_order,state,updated_reason)
values('pet','bundled/regression-pet',
  '{"vi":"Thú cưng kiểm thử","en":"Regression pet"}','{"vi":"Một người bạn nhỏ","en":"A small companion"}',
  '{"description":{"vi":"Kiểm thử.","en":"A test."},"try_prompt":{"vi":"Chào.","en":"Hi."},"needs":[]}',
  '🐾','var(--atum-pet-regression)','{"type":"bundled","slug":"regression-pet"}',false,90,'listed','pgtap_0152_fixture');
with offer as (
  insert into atum_private.catalog_offers(kind,item_id,price_protons,version,active,updated_reason)
  values('pet','bundled/regression-pet',500,1,true,'pgtap_0152_fixture') returning id, version, price_protons)
insert into atum_private.catalog_offer_versions(offer_id,version,price_protons) select id, version, price_protons from offer;
create temporary table paid_offer on commit drop as
  select id, version from atum_private.catalog_offers where kind = 'pet' and item_id = 'bundled/regression-pet' and active;
-- A hatch is an operation offer: something done once, never an item to own (plan review B4).
with offer as (
  insert into atum_private.catalog_offers(operation,price_protons,version,active,updated_reason)
  values('hatch_voxel',300,1,true,'pgtap_0152_fixture') returning id, version, price_protons)
insert into atum_private.catalog_offer_versions(offer_id,version,price_protons) select id, version, price_protons from offer;
create temporary table hatch_offer on commit drop as
  select id, version from atum_private.catalog_offers where operation = 'hatch_voxel' and active;

-- One request as the platform sees it: its own transaction outcome, or the refusal
-- it raised (and rolled back), so a test can replay it after the world changes.
create function pg_temp.request(buyer uuid, offer uuid, version integer, request uuid) returns jsonb
language plpgsql as $$
begin
  return atum.desktop_purchase_catalog_item(buyer, offer, version, request, null);
exception when others then
  return jsonb_build_object('error', sqlerrm);
end $$;
create function pg_temp.refused(result jsonb, reason text) returns boolean language sql as $$
  select coalesce(result->>'error' = reason or (result->>'outcome' = 'refused' and result->>'reason' = reason), false) $$;
create function pg_temp.debits(buyer uuid) returns bigint language sql as $$
  select count(*) from atum_private.proton_catalog_debits where user_id = buyer $$;
create function pg_temp.balance(buyer uuid) returns numeric language sql as $$
  select balance_protons from atum_private.proton_wallets where user_id = buyer $$;
create function pg_temp.owns(buyer uuid) returns bigint language sql as $$
  select count(*) from atum_private.catalog_entitlements
  where user_id = buyer and kind = 'pet' and item_id = 'bundled/regression-pet' and state = 'active' $$;

-- R5 (re-review 2026-09-12, G2-17·CM): a paid purchase refused while spending is off
-- must stay refused. The desktop kept the attempt and its "Check purchase" replayed the
-- same key once the switch was on, turning a status check into a real charge. The
-- desktop now drops the attempt; the platform must still never charge that key.
update atum_private.proton_commercial_settings set spending_enabled = false;
create temporary table r5_first on commit drop as select pg_temp.request('15200000-0000-4000-8000-000000000001',
  (select id from paid_offer), 1, '15200000-0000-4000-8000-0000000000a1') as r;
select ok(pg_temp.refused((select r from r5_first), 'feature_unavailable'),
  'R5: a paid purchase is refused while spending is off');
select is(pg_temp.debits('15200000-0000-4000-8000-000000000001') + pg_temp.owns('15200000-0000-4000-8000-000000000001'),
  0::bigint, 'R5: the refusal writes no debit and no entitlement');
update atum_private.proton_commercial_settings set spending_enabled = true;
create temporary table r5_replay on commit drop as select pg_temp.request('15200000-0000-4000-8000-000000000001',
  (select id from paid_offer), 1, '15200000-0000-4000-8000-0000000000a1') as r;
select ok(pg_temp.refused((select r from r5_replay), 'feature_unavailable'),
  'R5: replaying the refused key after spending opens is still that refusal, not a purchase');
select is(pg_temp.debits('15200000-0000-4000-8000-000000000001'), 0::bigint,
  'R5: the replay charges nothing');
select is(pg_temp.balance('15200000-0000-4000-8000-000000000001'), 1000::numeric,
  'R5: the balance is untouched');
select is(pg_temp.owns('15200000-0000-4000-8000-000000000001'), 0::bigint,
  'R5: and grants nothing');
select is(pg_temp.request('15200000-0000-4000-8000-000000000001', (select id from paid_offer), 1,
  '15200000-0000-4000-8000-0000000000a2')->>'outcome', 'completed',
  'R5: buying again is a new confirmation with a new key, and it completes');
select is(pg_temp.debits('15200000-0000-4000-8000-000000000001'), 1::bigint, 'R5: exactly one debit, for the new key');
select ok(pg_temp.refused(pg_temp.request('15200000-0000-4000-8000-000000000001', (select id from paid_offer), 1,
  '15200000-0000-4000-8000-0000000000a1'), 'feature_unavailable'),
  'R5: the first key stays refused even after the item is owned');

-- The same class, from the balance: an attempt refused for want of Protons whose
-- answer was lost must not buy when it is checked after a top-up.
create temporary table funds_first on commit drop as select pg_temp.request('15200000-0000-4000-8000-000000000002',
  (select id from paid_offer), 1, '15200000-0000-4000-8000-0000000000b1') as r;
select ok(pg_temp.refused((select r from funds_first), 'insufficient_protons'),
  'R5 class: a purchase above the balance is refused');
update atum_private.proton_wallets set balance_protons = balance_protons + 1000
  where user_id = '15200000-0000-4000-8000-000000000002';
select ok(pg_temp.refused(pg_temp.request('15200000-0000-4000-8000-000000000002', (select id from paid_offer), 1,
  '15200000-0000-4000-8000-0000000000b1'), 'insufficient_protons'),
  'R5 class: replaying it after a top-up is still the refusal');
select is(pg_temp.debits('15200000-0000-4000-8000-000000000002'), 0::bigint, 'R5 class: and charges nothing');
select is(pg_temp.request('15200000-0000-4000-8000-000000000002', (select id from paid_offer), 1,
  '15200000-0000-4000-8000-0000000000b2')->>'outcome', 'completed', 'R5 class: a new key buys');

-- And from the listing: an item delisted when the attempt ran and listed again later.
update atum_private.catalog_items set state = 'delisted' where kind = 'pet' and id = 'bundled/regression-pet';
select ok(pg_temp.refused(pg_temp.request('15200000-0000-4000-8000-000000000003', (select id from paid_offer), 1,
  '15200000-0000-4000-8000-0000000000c1'), 'offer_unavailable'),
  'R5 class: a delisted item is refused');
update atum_private.catalog_items set state = 'listed' where kind = 'pet' and id = 'bundled/regression-pet';
select ok(pg_temp.refused(pg_temp.request('15200000-0000-4000-8000-000000000003', (select id from paid_offer), 1,
  '15200000-0000-4000-8000-0000000000c1'), 'offer_unavailable'),
  'R5 class: replaying it after the item is listed again is still the refusal');
select is(pg_temp.debits('15200000-0000-4000-8000-000000000003') + pg_temp.owns('15200000-0000-4000-8000-000000000003'),
  0::bigint, 'R5 class: and charges and grants nothing');

-- And from the target: training for an agent that is not yet registered is denied, and
-- registering it later must not turn a replay of that key into a purchase.
insert into atum_private.catalog_items(kind,id,title,summary,detail,glyph,accent,source,sort_order,state,updated_reason)
values('skill','regression/training','{"vi":"Kỹ năng kiểm thử","en":"Regression skill"}','{"vi":"Kiểm thử","en":"Test"}',
  '{"description":{"vi":"Kiểm thử.","en":"A test."},"try_prompt":{"vi":"Viết.","en":"Write."},"needs":[]}',
  'T','var(--atum-regression)','{"type":"cloud_skill"}',91,'listed','pgtap_0152_fixture');
with offer as (
  insert into atum_private.catalog_offers(kind,item_id,price_protons,version,active,updated_reason)
  values('skill','regression/training',100,1,true,'pgtap_0152_fixture') returning id, version, price_protons)
insert into atum_private.catalog_offer_versions(offer_id,version,price_protons) select id, version, price_protons from offer;
create temporary table skill_offer on commit drop as
  select id, version from atum_private.catalog_offers where kind = 'skill' and item_id = 'regression/training' and active;
insert into atum.assistants(id,owner_user_id,identity_id,display_name) values
  ('15200000-0000-4000-8000-0000000000aa','15200000-0000-4000-8000-000000000003',null,'Not yet registered');
create function pg_temp.train(request uuid) returns jsonb language plpgsql as $$
begin
  return atum.desktop_purchase_catalog_item('15200000-0000-4000-8000-000000000003', (select id from skill_offer), 1,
    request, '15200000-0000-4000-8000-0000000000aa');
exception when others then
  return jsonb_build_object('error', sqlerrm);
end $$;
select ok(pg_temp.refused(pg_temp.train('15200000-0000-4000-8000-0000000000c3'), 'denied'),
  'R5 class: training an agent that is not registered is denied');
update atum.assistants set identity_id = '15200000-0000-4000-8000-0000000000ab'
  where id = '15200000-0000-4000-8000-0000000000aa';
select ok(pg_temp.refused(pg_temp.train('15200000-0000-4000-8000-0000000000c3'), 'denied'),
  'R5 class: replaying it after the agent is registered is still the refusal');
select is(pg_temp.train('15200000-0000-4000-8000-0000000000c4')->>'outcome', 'completed',
  'R5 class: a new key trains the registered agent');

-- 0130's one-time checkout of a hired agent is refused by the offer itself, with SQLSTATE
-- 22023 and the same message as the spending switch: it keeps raising and is never
-- recorded, so the key stays free for a hire.
insert into atum_private.catalog_items(kind,id,title,summary,detail,glyph,accent,source,sort_order,state,updated_reason)
values('agent','regression/employee','{"vi":"Nhân viên","en":"Employee"}','{"vi":"Kiểm thử","en":"Test"}',
  '{"description":{"vi":"Kiểm thử.","en":"A test."},"try_prompt":{"vi":"Chào.","en":"Hi."},"needs":[]}',
  'E','var(--atum-regression)','{"type":"cloud_agent"}',92,'listed','pgtap_0152_fixture');
with offer as (
  insert into atum_private.catalog_offers(kind,item_id,price_protons,version,active,updated_reason)
  values('agent','regression/employee',100,1,true,'pgtap_0152_fixture') returning id, version, price_protons)
insert into atum_private.catalog_offer_versions(offer_id,version,price_protons) select id, version, price_protons from offer;
select throws_ok(format($q$select atum.desktop_purchase_catalog_item('15200000-0000-4000-8000-000000000003', %L, 1,
    '15200000-0000-4000-8000-0000000000c5', null)$q$,
    (select id from atum_private.catalog_offers where kind = 'agent' and item_id = 'regression/employee')),
  '22023', 'feature_unavailable', 'the one-time checkout of an agent still raises');
select is((select count(*) from atum_private.catalog_purchase_requests
  where user_id = '15200000-0000-4000-8000-000000000003' and idempotency_key = '15200000-0000-4000-8000-0000000000c5'),
  0::bigint, 'and leaves no record behind');

-- A refusal is bound to its intent like any other outcome: the key cannot be reused
-- for another offer, version or target.
select ok(pg_temp.request('15200000-0000-4000-8000-000000000003', (select id from hatch_offer), 1,
  '15200000-0000-4000-8000-0000000000c1')->>'error' = 'idempotency_conflict',
  'a refused key cannot be spent on another offer');
select ok(pg_temp.request('15200000-0000-4000-8000-000000000003', (select id from paid_offer), 2,
  '15200000-0000-4000-8000-0000000000c1')->>'error' = 'idempotency_conflict',
  'or on another version of the same offer');

-- Plan review B4 (hatch authority): a hatch offer is an operation. Buying it as an
-- item is refused and can never leave a reusable entitlement behind.
select ok(pg_temp.refused(pg_temp.request('15200000-0000-4000-8000-000000000004', (select id from hatch_offer), 1,
  '15200000-0000-4000-8000-0000000000d1'), 'offer_unavailable'),
  'B4: a hatch operation cannot be bought through the item purchase');
select is((select count(*) from atum_private.catalog_entitlements e
  where e.user_id = '15200000-0000-4000-8000-000000000004') + pg_temp.debits('15200000-0000-4000-8000-000000000004'),
  0::bigint, 'B4: and leaves no entitlement and no debit');
select throws_ok($$insert into atum_private.catalog_offers(kind,item_id,operation,price_protons,version,active,updated_reason)
  values('pet','bundled/regression-pet','hatch_voxel',1,1,false,'pgtap_0152_both')$$,
  '23514', null, 'B5: an offer targets an item or an operation, never both');

-- G2-17: a purchase intent is bound to its account. B replaying A's key is B's own,
-- fresh intent: it never returns A's purchase and never touches A's ownership.
create temporary table intent_a on commit drop as select pg_temp.request('15200000-0000-4000-8000-000000000004',
  (select id from paid_offer), 1, '15200000-0000-4000-8000-0000000000e1') as r;
create temporary table intent_b on commit drop as select pg_temp.request('15200000-0000-4000-8000-000000000005',
  (select id from paid_offer), 1, '15200000-0000-4000-8000-0000000000e1') as r;
select is((select r->>'outcome' from intent_b), 'completed', 'another account''s key is a fresh purchase for this account');
select isnt((select r->'purchase'->>'id' from intent_b), (select r->'purchase'->>'id' from intent_a),
  'and never another account''s receipt');
select is(pg_temp.debits('15200000-0000-4000-8000-000000000004'), 1::bigint, 'the first account is charged once');
select is(pg_temp.owns('15200000-0000-4000-8000-000000000004'), 1::bigint, 'and still owns what it bought');

-- G2-17: a paid grant whose delivery failed recovers without a second charge. The
-- replay of a completed paid key returns the same receipt and moves nothing.
create temporary table intent_a_again on commit drop as select pg_temp.request('15200000-0000-4000-8000-000000000004',
  (select id from paid_offer), 1, '15200000-0000-4000-8000-0000000000e1') as r;
select is((select r->'purchase'->>'id' from intent_a_again), (select r->'purchase'->>'id' from intent_a),
  'a paid replay returns the original receipt');
select is(pg_temp.debits('15200000-0000-4000-8000-000000000004'), 1::bigint, 'and charges nothing more');
select is(pg_temp.balance('15200000-0000-4000-8000-000000000004'), 500::numeric, 'the balance moved once');
select is((atum.desktop_catalog_purchase('15200000-0000-4000-8000-000000000004',
  (select (r->'purchase'->>'id')::uuid from intent_a)))->'entitlement'->>'state', 'active',
  'the owner-bound lookup recovers the grant without buying');

-- Plan review B3: the confirmed version binds the price. A stale version answers
-- offer_changed and charges nothing; the key then retires with the old price.
create temporary table stale on commit drop as select pg_temp.request('15200000-0000-4000-8000-000000000005',
  (select id from paid_offer), 7, '15200000-0000-4000-8000-0000000000f1') as r;
select is((select r->>'outcome' from stale), 'offer_changed', 'B3: a stale version is offer_changed');
select is(pg_temp.request('15200000-0000-4000-8000-000000000005', (select id from paid_offer), 7,
  '15200000-0000-4000-8000-0000000000f1')->>'outcome', 'offer_changed', 'B3: replaying it stays offer_changed');
select ok(pg_temp.request('15200000-0000-4000-8000-000000000005', (select id from paid_offer), 1,
  '15200000-0000-4000-8000-0000000000f1')->>'error' = 'idempotency_conflict',
  'B3: the key cannot be re-pointed at the current version');
select is(pg_temp.debits('15200000-0000-4000-8000-000000000005'), 1::bigint,
  'B3: only the account''s own completed purchase is charged');

-- Plan review B1 (paid bytes through the owner's content store), in the Matrix era:
-- bytes reserved before their hash became catalog-owned can be neither confirmed nor
-- read afterwards, whoever reserved them.
insert into atum.principals(id,kind,state) values ('15200000-0000-4000-8000-000000000101','human','active');
insert into atum.principal_identities(issuer,subject,principal)
  values ('https://regressions.example.test','owner','15200000-0000-4000-8000-000000000101');
select set_config('test.agent', atum.matrix_assign_agent('15200000-0000-4000-8000-000000000101',
  'https://regressions.example.test','regression-agent','@regression-agent:example.test')::text, true);
select set_config('test.assistant', (select id::text from atum.assistants
  where owner_principal = '15200000-0000-4000-8000-000000000101'), true);
select is((atum.matrix_agent_skill('15200000-0000-4000-8000-000000000101', current_setting('test.assistant')::uuid,
  repeat('9',64), 'reserve', 40))->>'sha256', repeat('9',64), 'B1: owner bytes reserve while the hash is not the catalog''s');
insert into atum_private.catalog_items(kind,id,title,summary,detail,glyph,accent,source,sort_order,updated_reason) values
  ('skill','regression/protected','{"vi":"Kiểm thử"}','{"vi":"Bảo vệ"}',
   '{"description":{"vi":"x"},"try_prompt":{"vi":"x"},"needs":[]}','★','blue',
   jsonb_build_object('type','catalog_bundle','sha256',repeat('9',64)),0,'pgtap_0152_fixture');
insert into atum_private.catalog_item_hashes(sha256,kind,item_id) values (repeat('9',64),'skill','regression/protected');
select throws_ok($$select atum.matrix_agent_skill('15200000-0000-4000-8000-000000000101',
  current_setting('test.assistant')::uuid, repeat('9',64), 'confirm', 40)$$,
  'PT409', 'catalog_owned', 'B1: once catalog-owned, a reservation can no longer be confirmed');
select throws_ok($$select atum.matrix_agent_skill('15200000-0000-4000-8000-000000000101',
  current_setting('test.assistant')::uuid, repeat('9',64), 'read')$$,
  'PT409', 'catalog_owned', 'B1: nor read, so it never reaches a second device');
select throws_ok($$select atum.desktop_read_assistant_skill_bundle('15200000-0000-4000-8000-000000000004',
  gen_random_uuid(), repeat('9',64))$$,
  '42501', 'catalog_owned', 'B1: the old app''s owner store refuses it before any ownership check');

-- R6 (the re-review): every call here is sequential, so none can observe the wallet or
-- refund locks; scripts/store-race-check.mjs races two real sessions for that.
select is((select count(*) from atum_private.catalog_purchases p where p.user_id::text like '15200000-%'
    and not exists (select 1 from atum_private.catalog_entitlements e where e.purchase_id = p.id)), 0::bigint,
  'every purchase this file made has its entitlement: nothing half-written');

select * from finish();
rollback;
