#!/usr/bin/env node
/**
 * store-race-check.mjs — the real two-session race harness for the Atum Store
 * purchase/refund locks.
 *
 * Why this exists: the pgTAP concurrency assertions in
 * supabase/tests/0121_atum_store_purchases.test.sql are two SEQUENTIAL calls
 * inside one transaction; they verify the second-call outcome but can never
 * observe a lock. This script runs two genuinely concurrent database sessions
 * (two separate `pg` Client connections, never a shared pool connection)
 * against the local Supabase Postgres and asserts the end state. This harness
 * — not the pgTAP assertions — is what guards the locks.
 *
 * What this catches, MEASURED — not asserted. Each mutant was applied to the
 * live function with `create or replace`, both suites run, then restored:
 *
 *   mutant                                    pgTAP 0121   this harness
 *   ----------------------------------------  -----------  ------------------
 *   (unmutated)                               0 failures   5/5 pass
 *   purchase: no wallet `for update` (0121)   0 failures   4 of 5 FAIL
 *   ...and no wallet upsert either            0 failures   4 of 5 FAIL
 *   refund: no purchase-row `for update`      0 failures   5/5 pass
 *   refund: no wallet `for update`            0 failures   5/5 pass
 *   refund: neither lock                      0 failures   refund-refund FAILS
 *
 * So the purchase wallet lock is guarded HERE and nowhere else — pgTAP is
 * blind to it, which is the finding this file exists to close. Refund-once
 * survives either refund lock alone because `proton_catalog_refunds.purchase_id`
 * is a primary key; with both gone the loser dies on that key with a raw
 * 23505 instead of `already_refunded`, and scenario 3 catches exactly that.
 *
 * To re-run the matrix: extract the function body from 0121, edit out one
 * lock, apply it with `create or replace`, run both suites, then re-apply the
 * original. A `pnpm db:reset` also restores it.
 *
 * Connection string convention follows scripts/verify-private-advisory-sql-consumer.mjs:
 *   CI_DATABASE_URL ?? postgresql://postgres:postgres@127.0.0.1:55322/postgres
 *
 * Data note: the harness writes real rows to the local database (a real race
 * needs committed, cross-session-visible data). Account ids are unique per
 * run so reruns never collide; the catalog fixtures (items race-check/paid-pet
 * and race-check/free-pet with their offers) are created once and reused.
 * Rows in the append-only ledgers (debits, refunds, offer versions, trial
 * grants, usage holds) cannot be deleted by design and remain until
 * `pnpm db:reset`. spending_enabled is toggled on for the run and restored.
 *
 * Those two fixture items used to break three pgTAP assertions in
 * `0121_atum_store_purchases.test.sql`, which compared the catalog projections
 * against a hardcoded count of 8. They now compare against what
 * `atum_private.catalog_items` actually holds, so the two suites are
 * order-independent and a real publish cannot fail a working projection.
 *
 * Usage: pnpm test:store-race   (requires the local stack: pnpm db:start)
 */
import { randomUUID } from 'node:crypto';
import assert from 'node:assert/strict';
import pg from 'pg';

const { Client } = pg;

const databaseUrl =
  process.env.CI_DATABASE_URL ??
  'postgresql://postgres:postgres@127.0.0.1:55322/postgres';

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

const results = [];
async function scenario(name, fn) {
  try {
    await fn();
    results.push({ name, ok: true });
    console.log(`PASS ${name}`);
  } catch (error) {
    results.push({ name, ok: false, detail: error.message });
    console.log(`FAIL ${name} — ${error.message}`);
  }
}

const PURCHASE_SQL =
  'select atum.desktop_purchase_catalog_item($1::uuid,$2::uuid,$3::integer,$4::uuid) as result';
const REFUND_SQL = 'select atum.refund_catalog_purchase($1::uuid,$2::text) as result';

// One RPC call in its own autocommit transaction; errors are returned, not
// thrown, so both racers' outcomes can be inspected.
// Since 0152 a purchase refusal made before any write (the spending switch, the balance,
// the listing, the target agent) is recorded against its key and returned, not raised.
// It is still a loss: nothing was charged. Report it as the error it replaced.
const REFUSAL_CODES = { feature_unavailable: '55000', denied: '42501' };
function outcome(value) {
  if (value?.outcome === 'refused') {
    return { ok: false, code: REFUSAL_CODES[value.reason] ?? '22023', message: value.reason, recorded: true };
  }
  return { ok: true, value };
}

async function callRpc(client, sql, params) {
  try {
    const result = await client.query(sql, params);
    return outcome(result.rows[0]?.result ?? null);
  } catch (error) {
    return { ok: false, code: error.code, message: error.message };
  }
}

let gateSeq = 0;
// A START BARRIER, not a mutex. Both sessions wait on the same advisory id
// OUTSIDE any transaction, take it in SHARED mode (which does not conflict
// with the other racer's), release it immediately, and only then open their
// transaction — so both RPC bodies genuinely overlap.
//
// The obvious-looking `begin; select pg_advisory_xact_lock(gate)` does NOT
// work: a transaction-scoped lock is held until commit, so the second session
// cannot start until the first has finished. That makes the pair strictly
// sequential — exactly the defect this harness exists to avoid, and invisible
// unless you measure it. A two-second sleep through the barrier must finish in
// about two seconds, not four.
async function gatedPair(control, clientA, clientB, sqlA, paramsA, sqlB, paramsB) {
  const gate = 907700 + gateSeq++;
  await control.query('select pg_advisory_lock($1)', [gate]);
  const run = (client, sql, params) => (async () => {
    await client.query('select pg_advisory_lock_shared($1)', [gate]);
    await client.query('select pg_advisory_unlock_shared($1)', [gate]);
    try {
      await client.query('begin');
      const result = await client.query(sql, params);
      await client.query('commit');
      return outcome(result.rows[0]?.result ?? null);
    } catch (error) {
      await client.query('rollback').catch(() => {});
      return { ok: false, code: error.code, message: error.message };
    }
  })();
  const promiseA = run(clientA, sqlA, paramsA);
  const promiseB = run(clientB, sqlB, paramsB);
  await sleep(150); // both sessions reach the gate before it opens
  await control.query('select pg_advisory_unlock($1)', [gate]);
  return Promise.all([promiseA, promiseB]);
}

// A fresh account with a known wallet balance. The priming catalog read runs
// ensure_proton_wallet once (topping up if the trial is still available) and
// the explicit trial-grant row then blocks any later top-up, so the pinned
// balance cannot move outside the scenario.
async function seedAccount(control, balance) {
  const userId = randomUUID();
  await control.query('insert into auth.users(id) values ($1)', [userId]);
  await control.query(
    "insert into atum.account_memberships(user_id,status,email_verified) values ($1,'active',true)",
    [userId],
  );
  await control.query('select atum.desktop_store_catalog($1)', [userId]);
  await control.query(
    `insert into atum_private.proton_trial_grants(user_id,amount_protons,subsidy_microcredits)
       values ($1,10000,1) on conflict (user_id) do nothing`,
    [userId],
  );
  await control.query(
    `insert into atum_private.proton_wallets(user_id,balance_protons,funded) values ($1,$2,true)
       on conflict (user_id) do update set balance_protons = $2`,
    [userId, balance],
  );
  return userId;
}

// Catalog fixtures: created once, reused across runs. If a real publish on
// this local database delisted or withdrew them, they are put back.
async function ensureCatalogOffer(control, { itemId, slug, price }) {
  await control.query(
    `insert into atum_private.catalog_items(
       kind,id,title,summary,detail,glyph,accent,source,featured,sort_order,state,updated_reason)
     values ('pet',$1::text,
       '{"vi":"Thú cưng kiểm tra hội tụ","en":"Race-check pet"}',
       '{"vi":"Một vật phẩm kiểm tra","en":"A race-check fixture"}',
       '{"description":{"vi":"Vật phẩm cho kiểm tra hội tụ.","en":"Fixture for the race check."},"try_prompt":{"vi":"Chào.","en":"Say hi."},"needs":[]}',
       '🐾','var(--atum-pet-race-check)',jsonb_build_object('type','bundled','slug',$2::text),
       false,90,'listed','store-race-check fixture')
     on conflict (kind,id) do update set state = 'listed', updated_reason = 'store-race-check fixture'`,
    [itemId, slug],
  );
  const active = await control.query(
    'select id, version, price_protons from atum_private.catalog_offers where kind = $1 and item_id = $2 and active',
    ['pet', itemId],
  );
  if (active.rows.length) {
    assert.equal(Number(active.rows[0].price_protons), price, `fixture offer ${itemId} price drifted`);
    return active.rows[0];
  }
  const existing = await control.query(
    'select id, version, price_protons from atum_private.catalog_offers where kind = $1 and item_id = $2',
    ['pet', itemId],
  );
  if (existing.rows.length) {
    assert.equal(Number(existing.rows[0].price_protons), price, `fixture offer ${itemId} price drifted`);
    await control.query('update atum_private.catalog_offers set active = true where id = $1', [existing.rows[0].id]);
    return existing.rows[0];
  }
  const offer = await control.query(
    `insert into atum_private.catalog_offers(kind,item_id,price_protons,version,active,updated_reason)
       values ('pet',$1,$2,1,true,'store-race-check fixture') returning id, version`,
    [itemId, price],
  );
  await control.query(
    'insert into atum_private.catalog_offer_versions(offer_id,version,price_protons) values ($1,1,$2)',
    [offer.rows[0].id, price],
  );
  return offer.rows[0];
}

async function ledgerState(control, userId) {
  const debits = await control.query(
    'select count(*)::integer as n, coalesce(sum(amount_protons),0)::text as total from atum_private.proton_catalog_debits where user_id = $1',
    [userId],
  );
  const entitlements = await control.query(
    "select count(*)::integer as n, count(*) filter (where state = 'active')::integer as active from atum_private.catalog_entitlements where user_id = $1",
    [userId],
  );
  const purchases = await control.query(
    'select count(*)::integer as n from atum_private.catalog_purchases where user_id = $1',
    [userId],
  );
  const wallet = await control.query(
    'select balance_protons::text as balance from atum_private.proton_wallets where user_id = $1',
    [userId],
  );
  return {
    debits: debits.rows[0].n,
    debitTotal: Number(debits.rows[0].total),
    entitlements: entitlements.rows[0].n,
    activeEntitlements: entitlements.rows[0].active,
    purchases: purchases.rows[0].n,
    balance: Number(wallet.rows[0]?.balance ?? NaN),
  };
}

const control = new Client({ connectionString: databaseUrl });
const clientA = new Client({ connectionString: databaseUrl });
const clientB = new Client({ connectionString: databaseUrl });

let originalSpending = null;
try {
  await control.connect();
  await clientA.connect();
  await clientB.connect();

  const settings = await control.query(
    'select spending_enabled from atum_private.proton_commercial_settings where singleton',
  );
  if (settings.rows.length !== 1) {
    throw new Error('store schema not found — start the local stack first (pnpm db:start && pnpm db:reset)');
  }
  originalSpending = settings.rows[0].spending_enabled;
  await control.query('update atum_private.proton_commercial_settings set spending_enabled = true where singleton');

  const paidOffer = await ensureCatalogOffer(control, {
    itemId: 'race-check/paid-pet', slug: 'race-check-paid-pet', price: 500,
  });
  const freeOffer = await ensureCatalogOffer(control, {
    itemId: 'race-check/free-pet', slug: 'race-check-free-pet', price: 0,
  });

  // 1. Two concurrent purchases of one paid offer, different idempotency keys.
  await scenario('purchase-double-debit', async () => {
    const userId = await seedAccount(control, 1000);
    const [a, b] = await gatedPair(
      control, clientA, clientB,
      PURCHASE_SQL, [userId, paidOffer.id, paidOffer.version, randomUUID()],
      PURCHASE_SQL, [userId, paidOffer.id, paidOffer.version, randomUUID()],
    );
    assert.ok(a.ok, `first purchase errored: ${a.message}`);
    assert.ok(b.ok, `second purchase errored: ${b.message}`);
    assert.deepEqual(
      [a.value.outcome, b.value.outcome].sort(),
      ['already_owned', 'completed'],
      'one purchase completes, the other returns already_owned',
    );
    const state = await ledgerState(control, userId);
    assert.equal(state.debits, 1, 'exactly one debit row');
    assert.equal(state.debitTotal, 500, 'the debit carries the offer price');
    assert.equal(state.activeEntitlements, 1, 'exactly one active entitlement');
    assert.equal(state.balance, 500, 'the wallet is down by exactly one price');
  });

  // 2. Two concurrent purchases with the SAME idempotency key.
  await scenario('purchase-same-idempotency', async () => {
    const userId = await seedAccount(control, 1000);
    const key = randomUUID();
    const [a, b] = await gatedPair(
      control, clientA, clientB,
      PURCHASE_SQL, [userId, paidOffer.id, paidOffer.version, key],
      PURCHASE_SQL, [userId, paidOffer.id, paidOffer.version, key],
    );
    assert.ok(a.ok, `first purchase errored: ${a.message}`);
    assert.ok(b.ok, `second purchase errored: ${b.message}`);
    assert.equal(a.value.outcome, 'completed');
    assert.equal(b.value.outcome, 'completed', 'the same key returns the recorded purchase');
    assert.equal(a.value.purchase.id, b.value.purchase.id, 'both calls return the same purchase');
    const state = await ledgerState(control, userId);
    assert.equal(state.purchases, 1, 'exactly one purchase row');
    assert.equal(state.debits, 1, 'exactly one debit row');
    assert.equal(state.activeEntitlements, 1, 'exactly one active entitlement');
    assert.equal(state.balance, 500, 'the wallet is down by exactly one price');
  });

  // 3. Two concurrent refunds of one paid purchase.
  await scenario('refund-refund', async () => {
    const userId = await seedAccount(control, 1000);
    const bought = await callRpc(clientA, PURCHASE_SQL, [userId, paidOffer.id, paidOffer.version, randomUUID()]);
    assert.ok(bought.ok && bought.value.outcome === 'completed', 'the seed purchase completes');
    const purchaseId = bought.value.purchase.id;
    const [a, b] = await gatedPair(
      control, clientA, clientB,
      REFUND_SQL, [purchaseId, 'store-race-check refund'],
      REFUND_SQL, [purchaseId, 'store-race-check refund'],
    );
    const succeeded = [a, b].filter((r) => r.ok);
    const refused = [a, b].filter((r) => !r.ok);
    assert.equal(succeeded.length, 1, 'exactly one refund succeeds');
    assert.equal(succeeded[0].value.status, 'refunded');
    assert.equal(refused.length, 1, 'exactly one refund is refused');
    assert.equal(refused[0].code, '22023', `the refusal is invalid_request, got ${refused[0].code}: ${refused[0].message}`);
    assert.ok(refused[0].message.includes('already_refunded'), `the refusal is already_refunded: ${refused[0].message}`);
    const refunds = await control.query(
      'select count(*)::integer as n from atum_private.proton_catalog_refunds where purchase_id = $1',
      [purchaseId],
    );
    assert.equal(refunds.rows[0].n, 1, 'exactly one refund row');
    const state = await ledgerState(control, userId);
    assert.equal(state.balance, 1000, 'the wallet is credited exactly once');
    const entitlement = await control.query(
      'select state from atum_private.catalog_entitlements where user_id = $1', [userId],
    );
    assert.equal(entitlement.rows[0]?.state, 'revoked', 'the entitlement is revoked once');
  });

  // 4. Two concurrent free acquisitions of one free item.
  await scenario('free-acquire-entitlement', async () => {
    const userId = await seedAccount(control, 1000);
    const [a, b] = await gatedPair(
      control, clientA, clientB,
      PURCHASE_SQL, [userId, freeOffer.id, freeOffer.version, randomUUID()],
      PURCHASE_SQL, [userId, freeOffer.id, freeOffer.version, randomUUID()],
    );
    assert.ok(a.ok, `first acquisition errored: ${a.message}`);
    assert.ok(b.ok, `second acquisition errored: ${b.message}`);
    assert.deepEqual(
      [a.value.outcome, b.value.outcome].sort(),
      ['already_owned', 'completed'],
      'one acquisition completes, the other returns already_owned',
    );
    const state = await ledgerState(control, userId);
    assert.equal(state.entitlements, 1, 'exactly one entitlement');
    assert.equal(state.debits, 0, 'a free acquisition writes no debit');
    assert.equal(state.balance, 1000, 'the wallet is untouched');
  });

  // 5. A purchase concurrent with a metered hold that would leave the wallet
  // short. The hold side holds the wallet row lock through a sleep, so with
  // the correct locks the purchase blocks until the hold commits and then
  // sees available below the price. Whichever side loses must lose with
  // insufficient_protons, and the wallet never goes negative.
  await scenario('purchase-vs-metered-hold', async () => {
    const userId = await seedAccount(control, 500);
    const grant = await control.query(
      'insert into atum.owner_managed_grants(subject_id,issued_microcredits) values ($1,5000000) returning id',
      [userId],
    );
    const reservationId = randomUUID();
    await control.query(
      `insert into atum.owner_managed_reservations(id,grant_id,subject_id,status,quoted_microcredits,
         access_alias,alias_version,provider,provider_model,provider_price_book_version,
         rate_cache_hit_100_picodollars,rate_cache_miss_100_picodollars,rate_output_100_picodollars,
         max_aggregate_input_tokens,max_aggregate_output_tokens,max_provider_calls,max_aggregate_request_bytes,expires_at)
       values ($1,$2,$3,'reserved',1000,'store-race','race-fixture','deepseek','deepseek-v4-flash','race-fixture',
         28,1400,2800,500000,8192,5,400000,now()+interval '5 minutes')`,
      [reservationId, grant.rows[0].id, userId],
    );
    // Reproduces the metered hold path (0109): wallet row lock first, then
    // refuse a hold that would leave the wallet short, then insert the hold.
    const holdSql = `do $$
declare bal numeric;
begin
  select w.balance_protons into bal from atum_private.proton_wallets w
    where w.user_id = '${userId}' for update;
  perform pg_sleep(0.35);
  if bal - atum_private.proton_held('${userId}') < 300 then
    raise exception 'insufficient_protons' using errcode = '22023';
  end if;
  insert into atum_private.proton_usage_holds(reservation_id,user_id,usd_vnd_rate,markup_bps,pricing_version,held_protons)
    values ('${reservationId}','${userId}',27000,15000,1,300);
end $$`;
    const holdPromise = (async () => {
      await clientB.query('begin');
      try {
        await clientB.query(holdSql);
        await clientB.query('commit');
        return { ok: true };
      } catch (error) {
        await clientB.query('rollback').catch(() => {});
        return { ok: false, code: error.code, message: error.message };
      }
    })();
    await sleep(150); // the hold session is inside its wallet lock, sleeping
    const purchase = await callRpc(clientA, PURCHASE_SQL, [userId, paidOffer.id, paidOffer.version, randomUUID()]);
    const hold = await holdPromise;

    assert.ok(purchase.ok !== hold.ok, 'exactly one of the purchase and the hold commits');
    const loser = purchase.ok ? hold : purchase;
    assert.equal(loser.code, '22023', `the loser is invalid_request, got ${loser.code}: ${loser.message}`);
    assert.ok(loser.message.includes('insufficient_protons'), `the loser gets insufficient_protons: ${loser.message}`);
    const state = await ledgerState(control, userId);
    assert.ok(state.balance >= 0, 'the wallet never goes negative');
    const holds = await control.query(
      'select count(*)::integer as n from atum_private.proton_usage_holds where user_id = $1', [userId],
    );
    if (purchase.ok) {
      assert.equal(state.debits, 1, 'the winning purchase leaves one debit');
      assert.equal(state.balance, 0, 'the winning purchase spends the wallet');
      assert.equal(holds.rows[0].n, 0, 'the losing hold leaves no hold row');
    } else {
      assert.equal(state.debits, 0, 'the losing purchase leaves no debit');
      assert.equal(state.balance, 500, 'the losing purchase spends nothing');
      assert.equal(holds.rows[0].n, 1, 'the winning hold leaves its hold row');
    }
  });
  await scenario('per-agent-training-races', async () => {
    const buyer = await seedAccount(control, 2000);
    const agentA = randomUUID(), agentB = randomUUID(), offer = randomUUID();
    const item = `race-check/training-${randomUUID()}`;
    await control.query(`insert into atum.assistants(id,owner_user_id,identity_id,display_name)
      values ($1,$3,$1,'Alice'),($2,$3,$2,'Bob')`, [agentA, agentB, buyer]);
    await control.query(`insert into atum_private.catalog_items(kind,id,title,summary,detail,glyph,accent,source,state,sort_order,updated_reason)
      values ('skill',$1,'{"vi":"Training"}','{"vi":"Training"}',
      '{"description":{"vi":"Training"},"try_prompt":{"vi":"Write"},"needs":[]}',
      'T','var(--atum-test)','{"type":"cloud_skill"}','listed',999,'training race fixture')`, [item]);
    await control.query(`insert into atum_private.catalog_offers(id,kind,item_id,price_protons,version,active,updated_reason)
      values ($1,'skill',$2,500,1,true,'training race fixture')`, [offer,item]);
    await control.query('insert into atum_private.catalog_offer_versions(offer_id,version,price_protons) values($1,1,500)',[offer]);
    const sql = 'select atum.desktop_purchase_catalog_item($1::uuid,$2::uuid,1,$3::uuid,$4::uuid) as result';
    const sameAgent = await gatedPair(control,clientA,clientB,
      sql,[buyer,offer,randomUUID(),agentA],sql,[buyer,offer,randomUUID(),agentA]);
    assert.ok(sameAgent.every(r=>r.ok), 'both intents resolve successfully');
    assert.deepEqual(sameAgent.map(r=>r.value.outcome).sort(),['already_owned','completed']);
    let state = await ledgerState(control,buyer);
    assert.equal(state.debits,1); assert.equal(state.balance,1500);
    const sharedKey = randomUUID();
    const differentAgents = await gatedPair(control,clientA,clientB,
      sql,[buyer,offer,sharedKey,agentA],sql,[buyer,offer,sharedKey,agentB]);
    assert.equal(differentAgents.filter(r=>r.ok).length,1,'one retry intent wins');
    assert.equal(differentAgents.find(r=>!r.ok).message,'idempotency_conflict');
    const second = await callRpc(control,sql,[buyer,offer,randomUUID(),agentB]);
    assert.ok(second.ok);
    state = await ledgerState(control,buyer);
    assert.equal(state.debits,2); assert.equal(state.entitlements,2); assert.equal(state.balance,1000);
  });
} finally {
  if (originalSpending !== null) {
    await control
      .query('update atum_private.proton_commercial_settings set spending_enabled = $1 where singleton', [originalSpending])
      .catch(() => {});
  }
  await Promise.allSettled([clientA.end(), clientB.end(), control.end()]);
}

const failed = results.filter((r) => !r.ok);
console.log(`STORE_RACE_SUMMARY passed=${results.length - failed.length} failed=${failed.length}`);
if (failed.length) process.exitCode = 1;
