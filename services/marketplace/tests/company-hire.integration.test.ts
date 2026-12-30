import { randomUUID } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { afterAll, beforeAll, expect, it } from 'vitest';
import { AtumStoreRepository } from '../packages/api/src/modules/atum-store/repository';
import { AtumStoreService } from '../packages/api/src/modules/atum-store/service';
import { PgProtonLedger } from '../packages/api/src/modules/proton-payment/ledger';

// Run against a disposable PG17 with the real 0142/0143 ledger loaded.
// The L1 readiness/sync functions below are contract fixtures, not L1 authority proof.
const dsn = process.env.ATUM_STORE_TEST_DSN!;
const repo = new AtumStoreRepository(dsn);
const ledger = new PgProtonLedger(dsn);
const payer = randomUUID(), seller = randomUUID(), offerId = randomUUID();
const orderIds = new Map<string, string>();
const orders = {
  findByTransaction: async (id: string) => orderIds.has(id) ? { id: orderIds.get(id)! } : null,
  create: async (input: any) => { const id = 'order_' + randomUUID(); orderIds.set(input.metadata.atum_store_transaction_id, id); return { id }; },
};
const service = new AtumStoreService({}, { repo, ledger, orders, offerable: async () => true });
beforeAll(async () => {
  for (const name of ['20261003000000_atum_store', '20261003010000_store_pets', '20261007000000_store_capabilities', '20261007010000_store_grants'])
    await repo.pool.query(readFileSync(new URL(`../packages/api/src/modules/atum-store/migrations/${name}.sql`, import.meta.url), 'utf8'));
  await repo.pool.query(`create table atum.hire_fixture(agent uuid primary key, enabled boolean default true, ready boolean default false, paid timestamptz, ended boolean default false, syncs int default 0);
    create function atum.company_hire_enabled(uuid,uuid) returns boolean language sql as 'select enabled from atum.hire_fixture where agent=$2';
    create function atum.company_hire_released(uuid,uuid,uuid) returns void language sql as 'update atum.hire_fixture set ended=true where agent=$2';
    create function atum.company_hire_ready(uuid,uuid) returns boolean language sql as 'select ready from atum.hire_fixture where agent=$2';
    create function atum.company_hire_sync(uuid,uuid,uuid,uuid,timestamptz,boolean) returns void language sql as
    'update atum.hire_fixture set paid=greatest(paid,$5),ended=$6,syncs=syncs+1 where agent=$2 and not ended';`);
  // Narrow account fixture; native company accounts are covered in assembly.
  await repo.pool.query(`do $$ begin execute replace(pg_get_functiondef('ledger._accounts(uuid)'::regprocedure),
    'kind = ''human''', 'kind in (''human'',''organization'')');
    execute replace(pg_get_functiondef('ledger.balances(uuid)'::regprocedure),
    'kind = ''human''', 'kind in (''human'',''organization'')'); end $$`);
  await repo.pool.query("insert into atum.principals values ($1,'organization','active'),($2,'human','active')", [payer, seller]);
  await repo.pool.query("select ledger.topup($1,1000000,'fixture','fixture-topup')", [payer]);
  await repo.bindCustomer(payer, 'customer_fixture');
  await repo.pool.query(`insert into atum_store.catalog_item(item_id,kind,title,summary,description,try_prompt,needs,glyph,accent)
    values ('agent/researcher','agent','{}','{}','{}','{}','[]','x','#123456');
    insert into atum_store.protected_revision(revision,item_id,body) values (repeat('a',64),'agent/researcher','reviewed');`);
  await repo.pool.query(`insert into atum_store.offer_version(offer_id,version,item_id,medusa_offer_id,medusa_variant_id,seller_id,seller_principal,price_micro_protons,renewal_price_micro_protons,scope,billing_interval,delivery,protected_revision)
    values ($1,1,'agent/researcher','offer_fixture','variant_fixture','seller_fixture',$2,100,100,'agent','month','cloud',repeat('a',64))`, [offerId, seller]);
});
afterAll(async () => { await repo.pool.end(); await (ledger as any).pool.end(); });
async function hire(targetOffer=offerId, principal=payer) {
  const agent = randomUUID(), key = randomUUID();
  await repo.pool.query('insert into atum.hire_fixture(agent) values ($1)', [agent]);
  // Quote personalization is account-wide; read the current version for each attempt.
  const quote = await repo.purchaseOffer(principal, targetOffer);
  const intent = { idempotencyKey: key, offerId: targetOffer, offerVersion: Number(quote.version), assistantId: agent, consentRenewal: true };
  const buy = () => service.purchase({ principal, assistantId: agent }, intent);
  return { agent, key, buy };
}
async function settlements(key: string) {
  const row = await repo.getPurchase(payer, key);
  return (await repo.pool.query("select count(*)::int n from ledger.operations where idempotency_key=$1", [`store:${row.id}:settle`])).rows[0].n;
}
it('holds at 29 minutes, settles only on ready, grants and syncs; replay and second key do not charge twice', async () => {
  const h = await hire();
  expect(await h.buy()).toMatchObject({outcome:'purchased',entitlement:null});
  await repo.pool.query("update atum_store.purchase set created_at=now()-interval '29 minutes' where idempotency_key=$1", [h.key]);
  expect(await h.buy()).toMatchObject({entitlement:null}); expect(await settlements(h.key)).toBe(0);
  const quote = await repo.purchaseOffer(payer, offerId);
  expect(await service.purchase({principal:payer,assistantId:h.agent},{idempotencyKey:randomUUID(),offerId,offerVersion:Number(quote.version),assistantId:h.agent,consentRenewal:true})).toMatchObject({outcome:'already_owned',pending:true,entitlement:null});
  await repo.pool.query('update atum.hire_fixture set ready=true where agent=$1',[h.agent]);
  expect(await h.buy()).toMatchObject({purchase:{state:'completed'},entitlement:{state:'active'}});
  await h.buy(); expect(await settlements(h.key)).toBe(1);
  expect((await repo.pool.query('select paid from atum.hire_fixture where agent=$1',[h.agent])).rows[0].paid).toBeTruthy();
});
it('releases at 30 minutes, keeps refusal on replay and ignores late ready', async () => {
  const h = await hire(); await h.buy();
  await repo.pool.query("update atum_store.purchase set created_at=now()-interval '30 minutes' where idempotency_key=$1", [h.key]);
  expect(await h.buy()).toEqual({outcome:'refused',code:'delivery_unavailable'});
  await repo.pool.query('update atum.hire_fixture set ready=true where agent=$1',[h.agent]);
  expect(await h.buy()).toEqual({outcome:'refused',code:'delivery_unavailable'});
  expect(await settlements(h.key)).toBe(0);
  const row = await repo.getPurchase(payer,h.key);
  expect(await ledger.release(row.ledger_hold_id,`store:${row.id}:release`)).toBeTruthy();
});
it.each(['hold','order','settle','grant'])('repairs a crash after %s with exactly one settlement', async boundary => {
  const h = await hire(); await repo.pool.query('update atum.hire_fixture set ready=true where agent=$1',[h.agent]);
  const target:any = boundary==='hold' || boundary==='settle' ? ledger : boundary==='order' ? orders : repo;
  const method = {hold:'hold',order:'create',settle:'settlePurchase',grant:'createEntitlement'}[boundary]!;
  const original = target[method].bind(target); let crashed = false;
  target[method] = async (...args:any[]) => { const result = await original(...args); if(!crashed){crashed=true;throw Error('crash');} return result; };
  try { await expect(h.buy()).rejects.toThrow('crash'); } finally { target[method]=original; }
  expect(await h.buy()).toMatchObject({purchase:{state:'completed'},entitlement:{state:'active'}});
  expect(await settlements(h.key)).toBe(1);
});
it('renewal advances paid-through; cancellation, lapse and reversal re-sync every run', async () => {
  const h = await hire(); await repo.pool.query('update atum.hire_fixture set ready=true where agent=$1',[h.agent]);
  const bought:any = await h.buy(), id = bought.entitlement.id;
  await repo.pool.query("update atum_store.entitlement set renew_at=now()-interval '1 minute' where id=$1",[id]);
  await repo.pool.query('update atum.hire_fixture set paid=(select renew_at from atum_store.entitlement where id=$1) where agent=$2',[id,h.agent]);
  await service.processDueRenewals(); await service.syncCompanyHires();
  const e = (await repo.pool.query('select * from atum_store.entitlement where id=$1',[id])).rows[0];
  expect(new Date(e.renew_at).getTime()).toBeGreaterThan(Date.now());
  await service.cancel(payer,id); await service.syncCompanyHires();
  expect((await repo.pool.query('select paid from atum.hire_fixture where agent=$1',[h.agent])).rows[0].paid).toEqual(e.renew_at);
  await repo.pool.query("update atum_store.entitlement set subscription_state='lapsed' where id=$1",[id]);
  await service.syncCompanyHires();
  await service.reversePurchase(bought.purchase.id,'fixture reversal','operator'); await service.syncCompanyHires();
  expect((await repo.pool.query('select ended from atum.hire_fixture where agent=$1',[h.agent])).rows[0].ended).toBe(true);
});

it('repairs a lost settle reply across the timeout without reversing or double charging', async () => {
  const h = await hire(); await repo.pool.query('update atum.hire_fixture set ready=true where agent=$1',[h.agent]);
  const settle = ledger.settlePurchase.bind(ledger);
  ledger.settlePurchase = async (...args: Parameters<typeof settle>) => { await settle(...args); throw Error('lost settle'); };
  try { await expect(h.buy()).rejects.toThrow('lost settle'); } finally { ledger.settlePurchase=settle; }
  await repo.pool.query("update atum_store.purchase set created_at=now()-interval '31 minutes' where idempotency_key=$1",[h.key]);
  expect(await h.buy()).toMatchObject({purchase:{state:'completed'}});
  expect(await settlements(h.key)).toBe(1);
});
it('failed renewal lapses without a second settlement; sync keeps the previous paid period', async () => {
  const h = await hire(); await repo.pool.query('update atum.hire_fixture set ready=true where agent=$1',[h.agent]);
  const bought:any = await h.buy(), id = bought.entitlement.id;
  await repo.pool.query("update atum_store.entitlement set renew_at=now()-interval '1 minute' where id=$1",[id]);
  const old = (await repo.pool.query('select renew_at from atum_store.entitlement where id=$1',[id])).rows[0].renew_at;
  await repo.pool.query('update atum.hire_fixture set paid=$1 where agent=$2',[old,h.agent]);
  const balance = (await repo.pool.query('select ledger.balances($1) b',[payer])).rows[0].b;
  // Exhaust the wallet with a real hold. Nothing is spent outside this disposable DB.
  const block = await ledger.hold(payer,BigInt(balance.available),`block:${h.key}`);
  try {
    await service.processDueRenewals(); await service.syncCompanyHires();
    expect((await repo.pool.query('select subscription_state from atum_store.entitlement where id=$1',[id])).rows[0].subscription_state).toBe('lapsed');
    expect((await repo.pool.query('select paid from atum.hire_fixture where agent=$1',[h.agent])).rows[0].paid).toEqual(old);
  } finally { await ledger.release(block.hold,`unblock:${h.key}`); }
});

it('disabled company renewal lapses without charging while another company renews', async () => {
  const other=randomUUID();
  await repo.pool.query("insert into atum.principals values($1,'organization','active')",[other]);
  await repo.pool.query("select ledger.topup($1,1000000,'other-company','other-topup')",[other]);
  await repo.bindCustomer(other,'other_customer');
  const a = await hire(), b = await hire(offerId,other);
  await repo.pool.query('update atum.hire_fixture set ready=true where agent=any($1::uuid[])',[[a.agent,b.agent]]);
  const aa:any=await a.buy(), bb:any=await b.buy();
  await repo.pool.query('update atum.hire_fixture set enabled=false where agent=$1',[a.agent]);
  await repo.pool.query("update atum_store.entitlement set renew_at=now()-interval '1 minute' where id=any($1::uuid[])",[[aa.entitlement.id,bb.entitlement.id]]);
  await service.processDueRenewals();
  const states=(await repo.pool.query('select id,subscription_state,renew_at from atum_store.entitlement where id=any($1::uuid[])',[[aa.entitlement.id,bb.entitlement.id]])).rows;
  expect(states.find(r=>r.id===aa.entitlement.id).subscription_state).toBe('lapsed');
  expect(new Date(states.find(r=>r.id===bb.entitlement.id).renew_at).getTime()).toBeGreaterThan(Date.now());
});
it('in-window ready receipt settles on a delayed pass after thirty minutes', async () => {
  const h=await hire(); await h.buy();
  await repo.pool.query('update atum.hire_fixture set ready=true where agent=$1',[h.agent]);
  await repo.pool.query("update atum_store.purchase set created_at=now()-interval '31 minutes' where idempotency_key=$1",[h.key]);
  expect(await h.buy()).toMatchObject({purchase:{state:'completed'}});
  expect(await settlements(h.key)).toBe(1);
});
it('zero-price no-ready timeout refuses without releasing a nonexistent hold', async () => {
  const free=randomUUID();
  await repo.pool.query(`insert into atum_store.offer_version(offer_id,version,item_id,medusa_offer_id,medusa_variant_id,seller_id,seller_principal,price_micro_protons,renewal_price_micro_protons,scope,billing_interval,delivery,protected_revision)
    values($1,1,'agent/researcher','offer_free','variant_free','seller_fixture',$2,0,0,'agent','month','cloud',repeat('a',64))`,[free,seller]);
  const h=await hire(free); await h.buy();
  await repo.pool.query("update atum_store.purchase set created_at=now()-interval '31 minutes' where idempotency_key=$1",[h.key]);
  expect(await h.buy()).toEqual({outcome:'refused',code:'delivery_unavailable'});
});
