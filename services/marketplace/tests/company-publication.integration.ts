import assert from 'node:assert/strict';
import { readFileSync, mkdtempSync, writeFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Pool } from 'pg';
import { createHash } from 'node:crypto';
import publish from '../packages/api/src/scripts/publish-atum-store-shelf';
import { STORE_MIGRATIONS } from '../packages/api/src/scripts/migrate-atum-store';
import { AtumStoreRepository } from '../packages/api/src/modules/atum-store/repository';
import { projectStoreCatalog } from '../../../apps/shell/src/lib/matrix-store';
const dsn=process.env.ATUM_STORE_TEST_DSN!;
assert.match(dsn,/127\.0\.0\.1:55674\//);
const pool=new Pool({connectionString:dsn});
const dir=mkdtempSync(join(tmpdir(),'company-publication-'));
const repo=new AtumStoreRepository(dsn);
try {
 await pool.query('create extension pgcrypto');
 for (let pass=0;pass<2;pass++) for(const migration of STORE_MIGRATIONS)
   await pool.query(readFileSync(`services/marketplace/packages/api/src/modules/atum-store/migrations/${migration}`,'utf8'));
 const fixture=JSON.parse(readFileSync('spec/company-store/v1/examples.json','utf8')).item;
 const body='Reviewed fixture persona and skills'; const revision=createHash('sha256').update(body).digest('hex');
 await pool.query('insert into atum_store.protected_revision(revision,item_id,body) values($1,$2,$3)',[revision,fixture.itemId,body]);
 const entry={...fixture, audiences:['company'],offer:{id:fixture.offer.id, version:3, medusaOfferId:'offer_fixture',sellerId:'seller_fixture',sellerPrincipal:'05450000-0000-4000-8000-000000000002',priceMicroProtons:'8000000000',renewalPriceMicroProtons:'39000000000',scope:'agent',billingInterval:'month',delivery:'cloud',protectedRevision:revision}};
 const file=join(dir,'manifest.json');writeFileSync(file,JSON.stringify([entry]));
 process.env.DATABASE_URL=dsn;process.env.ATUM_STORE_OPERATOR_KEY='fixture-key-at-least-32-characters-long';process.env.ATUM_STORE_SHELF_MANIFEST=file;process.env.ATUM_STORE_GATEWAY_DELIVERY='ready';
 const container={resolve:(key:string)=>key==='query'?{graph:async()=>({data:[{id:'offer_fixture',seller:{id:'seller_fixture'},variant_id:'variant_fixture'}]})}:{listSellers:async()=>[{external_id:entry.offer.sellerPrincipal}]}};
 await publish({container} as any);await publish({container} as any);
 const buyer='05450000-0000-4000-8000-000000000003';
 const companyItem=(await repo.listItems(buyer))[0];
 assert.deepEqual(companyItem.audiences,['company']);
 assert.equal(companyItem.offer!.version,5);assert.equal(companyItem.offer!.priceMicroProtons,8000000000n);assert.equal(companyItem.offer!.renewalPriceMicroProtons,39000000000n);
 await pool.query(`insert into atum_store.purchase(id,principal,idempotency_key,offer_id,offer_version,assistant_id,item_id,kind,delivery,billing_interval,amount_micro_protons,seller_id,seller_principal,medusa_offer_id,medusa_variant_id,transaction_id,ledger_settled)
 values(gen_random_uuid(),$1,gen_random_uuid(),$2,5,gen_random_uuid(),$3,'agent','cloud','month',8000000000,'seller_fixture',$4,'offer_fixture','variant_fixture','fixture-order',true)`,[buyer,entry.offer.id,entry.itemId,entry.offer.sellerPrincipal]);
 const repeat=(await repo.listItems(buyer))[0].offer!;
 assert.equal(repeat.version,6);assert.equal(repeat.priceMicroProtons,39000000000n);assert.equal(repeat.renewalPriceMicroProtons,39000000000n);
 // Project JSON wire values exactly as the API serializes bigints.
 const wire=JSON.parse(JSON.stringify(companyItem,(_,v)=>typeof v==='bigint'?Number(v):v));
 assert.equal(projectStoreCatalog({items:[wire]},[]).length,0);
 assert.equal(projectStoreCatalog({items:[wire]},[],'company').length,1);
 // Omitted audiences get the back-compatible personal default on re-publication.
 const {audiences,...legacy}=entry;writeFileSync(file,JSON.stringify([legacy]));await publish({container} as any);
 assert.deepEqual((await repo.listItems(buyer))[0].audiences,['personal']);
 console.log('COMPANY_PUBLICATION_PG_OK idempotent migration/publish, audience persistence/projection, quotes=5/6 first=8000000000 repeat=39000000000 renewal=39000000000, legacy personal');
} finally {await pool.end();await repo.pool.end();rmSync(dir,{recursive:true});}
