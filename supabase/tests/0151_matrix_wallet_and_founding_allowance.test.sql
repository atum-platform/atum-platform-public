begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(66);

-- The new app's Protons on the ledger (G2-01·CM): the founding allowance (O13) and the
-- MAS principal's wallet and activity reads.

select has_function('atum', 'matrix_wallet', array['uuid'], 'the wallet read exists');
select has_function('atum', 'matrix_wallet_history', array['uuid', 'integer', 'timestamptz', 'uuid'],
  'the activity read exists');
select ok(has_function_privilege('service_role', 'atum.matrix_wallet(uuid)', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.matrix_wallet_history(uuid,integer,timestamptz,uuid)', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.matrix_starter_grant(uuid)', 'EXECUTE'),
  'the platform may read wallets and grant allowances');
select ok(not has_function_privilege('anon', 'atum.matrix_wallet(uuid)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum.matrix_wallet(uuid)', 'EXECUTE')
  and not has_function_privilege('public', 'atum.matrix_wallet(uuid)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum.matrix_wallet_history(uuid,integer,timestamptz,uuid)', 'EXECUTE')
  and not has_function_privilege('public', 'atum.matrix_wallet_history(uuid,integer,timestamptz,uuid)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum.matrix_starter_grant(uuid)', 'EXECUTE')
  and not has_function_privilege('public', 'atum.matrix_starter_grant(uuid)', 'EXECUTE'),
  'no client role, and nobody by default, can read a wallet or grant itself Protons');
select ok(not has_function_privilege('ledger_service', 'atum.matrix_starter_grant(uuid)', 'EXECUTE')
  and not has_function_privilege('ledger_service', 'atum.matrix_wallet(uuid)', 'EXECUTE')
  and not has_function_privilege('ledger_service', 'atum.matrix_wallet_history(uuid,integer,timestamptz,uuid)', 'EXECUTE')
  and not has_function_privilege('anon', 'atum.matrix_wallet_history(uuid,integer,timestamptz,uuid)', 'EXECUTE'),
  'the gateway and marketplace role cannot grant allowances or read wallets through these');
select ok(not has_table_privilege('service_role', 'ledger.allowance_claims', 'SELECT')
  and not has_table_privilege('service_role', 'ledger.allowance_policy', 'UPDATE')
  and not has_table_privilege('ledger_service', 'ledger.allowance_claims', 'SELECT')
  and not has_table_privilege('authenticated', 'ledger.allowance_claims', 'SELECT'),
  'allowance claims and policy are reachable only through the functions');
select is((select count(*) from unnest(array['atum.matrix_wallet(uuid)'::regprocedure,
    'atum.matrix_wallet_history(uuid,integer,timestamptz,uuid)'::regprocedure,
    'atum.matrix_starter_grant(uuid)'::regprocedure, 'ledger._guard_allowance_claim()'::regprocedure]) f
  join pg_proc p on p.oid = f
  where not exists (select 1 from unnest(coalesce(p.proconfig, '{}')) c where c like 'search_path=%pg_temp')),
  0::bigint, 'every new function searches pg_temp last');
select is((select checkout_open from ledger.settings), false, 'checkout for new-app accounts starts closed');
select is((select row(founding_amount, founding_slots, standard_amount, daily_limit)::text from ledger.allowance_policy),
  row(50000000000::bigint, 100, 10000000000::bigint, 25)::text,
  'the policy is O13: 50,000 Protons for 100 founding places, then 10,000, at most 25 grants a day');

insert into atum.principals (id, kind, state) values
  ('15100000-0000-4000-8000-00000000000a', 'human', 'active'),     -- A: founding
  ('15100000-0000-4000-8000-00000000000b', 'human', 'active'),     -- B: founding
  ('15100000-0000-4000-8000-00000000000c', 'human', 'active'),     -- C: standard
  ('15100000-0000-4000-8000-00000000000d', 'human', 'active'),     -- D: deferred founding
  ('15100000-0000-4000-8000-00000000000e', 'human', 'active'),     -- E: deferred standard
  ('15100000-0000-4000-8000-00000000000f', 'human', 'active'),     -- F: a 0144 grant without a claim
  ('15100000-0000-4000-8000-000000000010', 'human', 'active'),     -- G: never granted
  ('15100000-0000-4000-8000-000000000011', 'human', 'active'),     -- S: a seller
  ('15100000-0000-4000-8000-000000000012', 'agent', 'active'),
  ('15100000-0000-4000-8000-000000000013', 'human', 'suspended');

-- Two founding places left, and room in the day, whatever this database already holds.
update ledger.allowance_policy set
  founding_slots = (select count(*) from ledger.allowance_claims where kind = 'founding') + 2,
  daily_limit = 1000000;

create temporary table g_a on commit drop as select atum.matrix_starter_grant('15100000-0000-4000-8000-00000000000a') as r;
create temporary table g_b on commit drop as select atum.matrix_starter_grant('15100000-0000-4000-8000-00000000000b') as r;
create temporary table g_c on commit drop as select atum.matrix_starter_grant('15100000-0000-4000-8000-00000000000c') as r;
select is((select r from g_a), '{"state":"granted","kind":"founding","amount":50000000000}'::jsonb,
  'the first place gets the founding allowance, 50,000 Protons');
select is((select r from g_b), '{"state":"granted","kind":"founding","amount":50000000000}'::jsonb,
  'so does the last founding place');
select is((select r from g_c), '{"state":"granted","kind":"standard","amount":10000000000}'::jsonb,
  'after the founding places, the standard allowance, 10,000 Protons');
select is((ledger.balances('15100000-0000-4000-8000-00000000000a') ->> 'promo')::bigint, 50000000000::bigint,
  'the allowance lands in the promo bucket');
select is(atum.matrix_starter_grant('15100000-0000-4000-8000-00000000000a'), (select r from g_a),
  'asking again returns the same grant');
select is((select count(*) from ledger.operations
  where kind = 'grant_promo' and idempotency_key = 'starter:15100000-0000-4000-8000-00000000000a'), 1::bigint,
  'and moves nothing twice');
select is((ledger.balances('15100000-0000-4000-8000-00000000000a') ->> 'promo')::bigint, 50000000000::bigint,
  'the balance holds one allowance');
select is((select reason from (select o.result ->> 'reason' as reason from ledger.operations o
  where o.idempotency_key = 'starter:15100000-0000-4000-8000-00000000000c') x), 'starter',
  'the ledger records the standard allowance as 0144''s starter grant');
select is((select o.result ->> 'reason' from ledger.operations o
  where o.idempotency_key = 'starter:15100000-0000-4000-8000-00000000000a'), 'founding',
  'and the founding allowance as founding');

-- The day's limit: a place is kept, the grant waits.
update ledger.allowance_policy set
  founding_slots = founding_slots + 1,
  daily_limit = (select count(*) from ledger.allowance_claims where state = 'granted'
    and granted_at >= (date_trunc('day', now() at time zone 'Asia/Ho_Chi_Minh') at time zone 'Asia/Ho_Chi_Minh'));
select is(atum.matrix_starter_grant('15100000-0000-4000-8000-00000000000d'),
  '{"state":"deferred","kind":"founding","amount":50000000000}'::jsonb,
  'past the day''s limit the grant is deferred, keeping its founding place');
select is(atum.matrix_starter_grant('15100000-0000-4000-8000-00000000000e'),
  '{"state":"deferred","kind":"standard","amount":10000000000}'::jsonb,
  'the next person, asking after the places filled, is standard even though nobody got paid yet');
select is((ledger.balances('15100000-0000-4000-8000-00000000000d') ->> 'available')::bigint, 0::bigint,
  'a deferred grant moves no Protons');
select is(atum.matrix_starter_grant('15100000-0000-4000-8000-00000000000d') ->> 'state', 'deferred',
  'asking again the same day is still deferred');
update ledger.allowance_policy set daily_limit = daily_limit + 1;
select is(atum.matrix_starter_grant('15100000-0000-4000-8000-00000000000d'),
  '{"state":"granted","kind":"founding","amount":50000000000}'::jsonb,
  'when the day has room, the deferred founding grant lands in full');
select is(atum.matrix_starter_grant('15100000-0000-4000-8000-00000000000e') ->> 'state', 'deferred',
  'one grant of room is one grant');
update ledger.allowance_policy set daily_limit = 0;
select is(atum.matrix_starter_grant('15100000-0000-4000-8000-00000000000e') ->> 'state', 'deferred',
  'a limit of zero pauses every grant');
update ledger.allowance_policy set daily_limit = 1000000;
select is(atum.matrix_starter_grant('15100000-0000-4000-8000-00000000000e'),
  '{"state":"granted","kind":"standard","amount":10000000000}'::jsonb,
  'and lifting it grants what waited');
select is((select array_agg(kind order by seq) from ledger.allowance_claims
  where principal::text like '15100000-%'), array['founding', 'founding', 'standard', 'founding', 'standard'],
  'places follow the order people first asked');

-- The day is Vietnam's calendar day. A grant a minute before Vietnam's midnight belongs to
-- yesterday and one a minute after to today; a UTC day would disagree with one of the two
-- at any hour, so this pair pins the boundary.
insert into atum.principals (id, kind, state) values
  ('15100000-0000-4000-8000-000000000020', 'human', 'active'),     -- granted before midnight
  ('15100000-0000-4000-8000-000000000021', 'human', 'active'),     -- granted after midnight
  ('15100000-0000-4000-8000-000000000022', 'human', 'active'),     -- asks after the first
  ('15100000-0000-4000-8000-000000000023', 'human', 'active');     -- asks after the second
create temporary table vn on commit drop as
  select date_trunc('day', now() at time zone 'Asia/Ho_Chi_Minh') at time zone 'Asia/Ho_Chi_Minh' as midnight;
create function pg_temp.granted_today() returns integer language sql as $$
  select count(*)::integer from ledger.allowance_claims
  where state = 'granted' and granted_at >= (select midnight from vn) $$;
insert into ledger.allowance_claims (principal, kind, amount, state, claimed_at, granted_at, operation)
select '15100000-0000-4000-8000-000000000020', 'standard', 10000000000, 'granted',
  midnight - interval '1 minute', midnight - interval '1 minute',
  (ledger.grant_promo('15100000-0000-4000-8000-000000000020', 10000000000, 'starter',
    'starter:15100000-0000-4000-8000-000000000020') ->> 'operation')::uuid from vn;
update ledger.allowance_policy set daily_limit = pg_temp.granted_today() + 1;
select is(atum.matrix_starter_grant('15100000-0000-4000-8000-000000000022') ->> 'state', 'granted',
  'a grant a minute before Vietnam''s midnight counts for yesterday, not today');
update ledger.allowance_policy set daily_limit = pg_temp.granted_today() + 1;
insert into ledger.allowance_claims (principal, kind, amount, state, claimed_at, granted_at, operation)
select '15100000-0000-4000-8000-000000000021', 'standard', 10000000000, 'granted',
  midnight + interval '1 minute', midnight + interval '1 minute',
  (ledger.grant_promo('15100000-0000-4000-8000-000000000021', 10000000000, 'starter',
    'starter:15100000-0000-4000-8000-000000000021') ->> 'operation')::uuid from vn;
select is(atum.matrix_starter_grant('15100000-0000-4000-8000-000000000023') ->> 'state', 'deferred',
  'a grant a minute after Vietnam''s midnight counts for today');
update ledger.allowance_policy set daily_limit = 1000000;
select is(atum.matrix_starter_grant('15100000-0000-4000-8000-000000000023') ->> 'state', 'granted',
  'and the deferred grant lands once the day has room');

-- Who can hold an allowance.
select throws_ok($$select atum.matrix_starter_grant('15100000-0000-4000-8000-000000000012')$$,
  'matrix_denied', 'an agent gets no allowance');
select throws_ok($$select atum.matrix_starter_grant('15100000-0000-4000-8000-000000000013')$$,
  'matrix_denied', 'a suspended person gets no allowance');
select throws_ok($$select atum.matrix_starter_grant('15100000-0000-4000-8000-0000000000ff')$$,
  'matrix_denied', 'an unknown principal gets no allowance');

-- A 0144 grant the backfill did not see (one waiting on the lock while 0151 applied).
select ledger.grant_promo('15100000-0000-4000-8000-00000000000f', 10000000000, 'starter',
  'starter:15100000-0000-4000-8000-00000000000f');
select is(atum.matrix_starter_grant('15100000-0000-4000-8000-00000000000f'),
  '{"state":"granted","kind":"standard","amount":10000000000}'::jsonb,
  'an earlier starter grant is recorded as the standard allowance it was');
select is((ledger.balances('15100000-0000-4000-8000-00000000000f') ->> 'promo')::bigint, 10000000000::bigint,
  'and nothing more is granted');

-- Claims keep their place, kind and amount.
select throws_ok($$update ledger.allowance_claims set amount = 1
  where principal = '15100000-0000-4000-8000-00000000000a'$$,
  'P0001', 'ledger_allowance_claim_immutable', 'a claim''s amount never changes');
select throws_ok($$delete from ledger.allowance_claims where principal = '15100000-0000-4000-8000-00000000000a'$$,
  'P0001', 'ledger_allowance_claim_immutable', 'a claim is never deleted');

-- The wallet read.
select is(atum.matrix_wallet('15100000-0000-4000-8000-00000000000a') - 'allowance' - 'unbilled_micro_protons' - 'spendable_micro_protons',
  '{"unit":"micro_proton","balances":{"paid":0,"earned":0,"promo":50000000000,"held":0,"available":50000000000},"checkout_open":false}'::jsonb,
  'the wallet reports micro-Protons by bucket, what can be spent, and that buying is closed');
select is((atum.matrix_wallet('15100000-0000-4000-8000-00000000000a') -> 'allowance') - 'granted_at',
  '{"kind":"founding","state":"granted","amount":50000000000}'::jsonb, 'and which allowance the person got');
select is(atum.matrix_wallet('15100000-0000-4000-8000-000000000010') - 'unbilled_micro_protons' - 'spendable_micro_protons',
  '{"unit":"micro_proton","balances":{"paid":0,"earned":0,"promo":0,"held":0,"available":0},"allowance":null,"checkout_open":false}'::jsonb,
  'a person with no ledger accounts yet reads zeros and no allowance, never an error');
select throws_ok($$select atum.matrix_wallet('15100000-0000-4000-8000-000000000012')$$,
  'matrix_denied', 'an agent has no wallet');
select throws_ok($$select atum.matrix_wallet('15100000-0000-4000-8000-000000000013')$$,
  'matrix_denied', 'a suspended person reads no wallet');
update ledger.settings set checkout_open = true;
select is(atum.matrix_wallet('15100000-0000-4000-8000-00000000000a') -> 'checkout_open', 'true'::jsonb,
  'the operator''s checkout switch reaches the wallet');
update ledger.settings set checkout_open = false;

-- The activity read. Everything in this test shares one transaction time, so the rows
-- are spread over the last hour to pin their order.
select ledger.topup('15100000-0000-4000-8000-00000000000a', 100000000, 'payos-151', 'topup:151');
create temporary table ops on commit drop as select
  ledger.hold('15100000-0000-4000-8000-00000000000a', 10000000, 'usage', 'call-charged') as charged,
  ledger.hold('15100000-0000-4000-8000-00000000000a', 5000000, 'usage', 'call-released') as released,
  ledger.hold('15100000-0000-4000-8000-00000000000a', 3000000, 'usage', 'call-open') as open,
  ledger.hold('15100000-0000-4000-8000-00000000000a', 20000000, 'purchase', 'cart-151') as bought;
create temporary table closes on commit drop as select
  ledger.settle_usage(((select charged from ops) ->> 'hold')::uuid, 4000000, 'call-charged:settle') as settled,
  ledger.release(((select released from ops) ->> 'hold')::uuid, 'call-released:release') as released,
  ledger.settle_purchase(((select bought from ops) ->> 'hold')::uuid, '15100000-0000-4000-8000-000000000011',
    'order-151', 'capture:order-151') as sold;
create temporary table fix on commit drop as select
  ledger.reverse(((select settled from closes) ->> 'operation')::uuid, 'test: wrong charge', 'ops@atum', 'reverse:151') as r;
-- Spread the times: grant, topup, charged, released, open, purchase, reversal.
update ledger.pgledger_entries e set created_at = now() - interval '60 minutes'
  from ledger.pgledger_transfers t where t.id = e.transfer_id
  and t.metadata ->> 'reference' = 'founding' and e.account_id = (select promo from ledger.principal_accounts
    where principal = '15100000-0000-4000-8000-00000000000a');
update ledger.pgledger_entries e set created_at = now() - interval '50 minutes'
  from ledger.pgledger_transfers t where t.id = e.transfer_id and t.metadata ->> 'reference' = 'payos-151';
update ledger.holds set created_at = now() - interval '40 minutes' where id = ((select charged from ops) ->> 'hold')::uuid;
update ledger.holds set created_at = now() - interval '30 minutes' where id = ((select released from ops) ->> 'hold')::uuid;
update ledger.holds set created_at = now() - interval '20 minutes' where id = ((select open from ops) ->> 'hold')::uuid;
update ledger.holds set created_at = now() - interval '10 minutes' where id = ((select bought from ops) ->> 'hold')::uuid;
create temporary table page on commit drop as
  select atum.matrix_wallet_history('15100000-0000-4000-8000-00000000000a', 100, null, null) as r;

select is((select jsonb_agg(jsonb_build_array(e ->> 'kind', e ->> 'status', (e ->> 'amount')::bigint, e -> 'reference')
    order by n) from jsonb_array_elements((select r from page)) with ordinality x(e, n)),
  jsonb_build_array(
    jsonb_build_array('reversal', 'completed', 4000000, (select (settled ->> 'operation') from closes)),
    jsonb_build_array('purchase', 'charged', -20000000, 'order-151'),
    jsonb_build_array('usage', 'pending', -3000000, null),
    jsonb_build_array('usage', 'released', 0, null),
    jsonb_build_array('usage', 'charged', -4000000, null),
    jsonb_build_array('topup', 'completed', 100000000, 'payos-151'),
    jsonb_build_array('grant', 'completed', 50000000000, 'founding')),
  'activity is one row per event, newest first, signed as it changed what the person can spend');
select is((select (e ->> 'id')::uuid from jsonb_array_elements((select r from page)) e where e ->> 'status' = 'pending'),
  ((select open from ops) ->> 'hold')::uuid, 'a usage row is its hold');
select ok((select e ->> 'closed_at' is not null from jsonb_array_elements((select r from page)) e
  where e ->> 'kind' = 'usage' and e ->> 'status' = 'charged'), 'a charged row says when it was settled');
select is((select sum((e ->> 'amount')::bigint)::bigint from jsonb_array_elements((select r from page)) e),
  (ledger.balances('15100000-0000-4000-8000-00000000000a') ->> 'available')::bigint,
  'the rows add up to what the person can spend');
select is((atum.matrix_wallet_history('15100000-0000-4000-8000-000000000011', 100, null, null) -> 0) - 'id' - 'at'
    - 'closed_at',
  '{"kind":"sale","status":"completed","amount":14000000,"reference":"order-151"}'::jsonb,
  'the seller sees the sale: 70 percent of the price');
select is(jsonb_array_length(atum.matrix_wallet_history('15100000-0000-4000-8000-00000000000b', 100, null, null)), 1,
  'another person sees only their own activity');
select is(atum.matrix_wallet_history('15100000-0000-4000-8000-000000000010', 100, null, null), '[]'::jsonb,
  'a person with no ledger accounts has no activity');

-- Pages.
create temporary table p1 on commit drop as
  select atum.matrix_wallet_history('15100000-0000-4000-8000-00000000000a', 3, null, null) as r;
create temporary table p2 on commit drop as
  select atum.matrix_wallet_history('15100000-0000-4000-8000-00000000000a', 3,
    ((select r from p1) -> 2 ->> 'at')::timestamptz, ((select r from p1) -> 2 ->> 'id')::uuid) as r;
create temporary table p3 on commit drop as
  select atum.matrix_wallet_history('15100000-0000-4000-8000-00000000000a', 3,
    ((select r from p2) -> 2 ->> 'at')::timestamptz, ((select r from p2) -> 2 ->> 'id')::uuid) as r;
select is((select r from p1) || (select r from p2) || (select r from p3), (select r from page),
  'pages continue strictly after their cursor, with nothing missed or repeated');
select is(jsonb_array_length((select r from p3)), 1, 'the last page is short');
select throws_ok($$select atum.matrix_wallet_history('15100000-0000-4000-8000-00000000000a', 0, null, null)$$,
  'matrix_invalid', 'a page holds at least one row');
select throws_ok($$select atum.matrix_wallet_history('15100000-0000-4000-8000-00000000000a', 102, null, null)$$,
  'matrix_invalid', 'and at most 101');
select throws_ok($$select atum.matrix_wallet_history('15100000-0000-4000-8000-00000000000a', 10, now(), null)$$,
  'matrix_invalid', 'a cursor has both halves');
select throws_ok($$select atum.matrix_wallet_history('15100000-0000-4000-8000-000000000012', 10, null, null)$$,
  'matrix_denied', 'an agent has no activity to read');
select throws_ok($$select atum.matrix_wallet_history('15100000-0000-4000-8000-000000000013', 10, null, null)$$,
  'matrix_denied', 'a suspended person reads no activity');

select ok((select bool_and(ok) from ledger.check_invariants() where check_name <> 'holds_resolved_within_1h'),
  'the ledger stays balanced throughout');

-- The wallet with a hold open and money in every bucket.
select is(atum.matrix_wallet('15100000-0000-4000-8000-00000000000a') -> 'balances',
  ledger.balances('15100000-0000-4000-8000-00000000000a'), 'the wallet''s balances are the ledger''s');
select is((atum.matrix_wallet('15100000-0000-4000-8000-00000000000a') -> 'balances' ->> 'held')::bigint, 3000000::bigint,
  'an open reservation shows as held, not spendable');

-- Upgrades: 0144's grants became granted standard claims.
select ok(not exists (select 1 from ledger.operations o
    where o.kind = 'grant_promo' and o.idempotency_key like 'starter:%'
      and not exists (select 1 from ledger.allowance_claims c where c.operation = o.id)),
  'every starter grant on the ledger has its claim');
select ok(not exists (select 1 from ledger.allowance_claims c join ledger.operations o on o.id = c.operation
    where (o.result ->> 'amount')::bigint <> c.amount or o.principal <> c.principal),
  'and every granted claim matches its ledger operation');

-- Nothing here reaches a client: the ledger schema is still closed to the Data API.
select ok(not has_schema_privilege('authenticated', 'ledger', 'usage')
  and not has_schema_privilege('anon', 'ledger', 'usage'), 'the ledger stays out of the Data API');
select is((select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'ledger' and has_function_privilege('public', p.oid, 'execute')), 0::bigint,
  'no ledger function is executable by PUBLIC');
select is((select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'ledger' and not exists (select 1 from unnest(coalesce(p.proconfig, '{}')) c
    where c like 'search_path=%pg_temp')), 0::bigint, 'every ledger function searches pg_temp last');
select is((select count(*) from ledger.allowance_claims c where c.state = 'deferred'
  and c.principal::text like '15100000-%'), 0::bigint, 'nothing this test deferred is left waiting');

select * from finish();
rollback;
