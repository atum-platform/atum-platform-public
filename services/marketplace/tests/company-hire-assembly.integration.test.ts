import { randomUUID } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { resolve, dirname } from 'node:path';
import { expect, it } from 'vitest';
import { AtumStoreRepository } from '../packages/api/src/modules/atum-store/repository';
import { AtumStoreService } from '../packages/api/src/modules/atum-store/service';
import { PgProtonLedger } from '../packages/api/src/modules/proton-payment/ledger';
import { publicValue } from '../packages/api/src/api/atum-store/_shared';
import recoverJob from '../packages/api/src/jobs/atum-store-recovery';
import { companyStore } from '../../../apps/shell/src/lib/matrix-company-store';
import { verifyStoreAssertion } from '../../../packages/store-contract/src/service-assertion';

// Full L1 migrations, real Shell, real Marketplace repository/service/job/ledger.
// MAS and Medusa order creation are local external-system adapters; neither SQL
// authority nor the seven company RPCs are replaced. No cloud or real funds.
it('Shell identity → company hold → authenticated ready → recovery → paid turn, expiry, timeout, duplicate and member denial', async () => {
  const dsn = process.env.ATUM_STORE_TEST_DSN!;
  const repo = new AtumStoreRepository(dsn), ledger = new PgProtonLedger(dsn);
  const client = await repo.pool.connect();
  try {
    const dir = (await client.query('show data_directory')).rows[0].data_directory;
    if (!dir.includes('/atum-generic-pgtap.')) throw Error('disposable harness required');
    function sqlFile(file: string): string {
      return readFileSync(file, 'utf8').replace(/^\\ir (.+)$/gm, (_, path) => sqlFile(resolve(dirname(file), path.trim())));
    }
    await client.query('create extension if not exists pgtap with schema extensions; set search_path=public,extensions; select no_plan()');
    await client.query(sqlFile(resolve('supabase/tests/fixtures/0467_company_host.seed.sql')));
    const settings = (await client.query(`select current_setting('d0.company') company,current_setting('d0.owner') owner,
      current_setting('d0.member') member,current_setting('d0.issuer') issuer`)).rows[0];
    const {company, owner, member, issuer} = settings;
    await client.query('select atum_private.company_member_ref($1,$2)', [company,member]);
    await client.query('insert into atum_private.company_hire_policy(company,enabled) values($1,true)', [company]);
    await client.query('update atum_private.company_agent_listings set live=true');
    await client.query("select ledger._topup($1,1000000000,'L4','l4-topup',atum_private.company_ledger_accounts($1))", [company]);
    for (const name of ['20261003000000_atum_store','20261003010000_store_pets','20261007000000_store_capabilities','20261007010000_store_grants'])
      await client.query(readFileSync(new URL(`../packages/api/src/modules/atum-store/migrations/${name}.sql`, import.meta.url),'utf8'));
    const offerId='05440000-0000-4000-8000-000000000001', seller=randomUUID();
    await client.query("insert into atum.principals(id,kind,state) values($1,'human','active')", [seller]);
    await repo.bindCustomer(company,'customer_l4');
    await client.query(`insert into atum_store.catalog_item(item_id,kind,title,summary,description,try_prompt,needs,glyph,accent)
      values ('agent/researcher','agent','{}','{}','{}','{}','[]','x','#123456');
      insert into atum_store.protected_revision(revision,item_id,body) values(repeat('a',64),'agent/researcher','reviewed')`);
    await client.query(`insert into atum_store.offer_version(offer_id,version,item_id,medusa_offer_id,medusa_variant_id,seller_id,seller_principal,price_micro_protons,renewal_price_micro_protons,scope,billing_interval,delivery,protected_revision)
      values($1,1,'agent/researcher','offer_l4','variant_l4','seller_l4',$2,100,100,'agent','month','cloud',repeat('a',64))`,[offerId,seller]);
    const orderIds=new Map<string,string>();
    const service=new AtumStoreService({}, {repo,ledger,offerable:async()=>true,orders:{
      findByTransaction:async id=>orderIds.has(id)?{id:orderIds.get(id)!}:null,
      create:async (input:any)=>{const id='order_'+randomUUID();orderIds.set(input.metadata.atum_store_transaction_id,id);return {id};},
    }});
    // Real typed RPC argument names. A typo or return-shape mismatch fails here.
    const rpc=async(name:string,args:any)=> {
      if(!/^company_(store|hire)_[a-z_]+$/.test(name)) throw Error(name);
      const entries=Object.entries(args);
      const q=`select to_jsonb(atum.${name}(${entries.map(([k],i)=>`${k} => $${i+1}`).join(',')})) result`;
      return (await client.query(q,entries.map(([,v])=>v))).rows[0].result;
    };
    const fixture=JSON.parse(readFileSync(resolve('spec/company-store/v1/examples.json'),'utf8'));
    const secret='L4-local-assertion-key-at-least-32-bytes';let masCalls=0;
    const shell=companyStore(rpc,()=>({origin:'https://market.test',key:secret}),async(url,options)=>{
      const path=new URL(String(url)).pathname;
      if(path.endsWith('/catalog')) {
        const quote=await repo.purchaseOffer(company,offerId);
        return Response.json({items:[{...fixture.item,offer:{...fixture.item.offer,id:offerId,version:Number(quote.version),priceMicroProtons:100}}]});
      }
      if(path.endsWith('/purchases')) {
        const body=String(options!.body);
        const identity=verifyStoreAssertion(new Headers(options!.headers).get('X-Atum-Store-Assertion')!,{method:'POST',path,body},secret);
        expect(identity.principal).toBe(company);
        return Response.json(publicValue(await service.purchase(identity,JSON.parse(body))));
      }
      throw Error('unexpected transport '+path);
    },()=>true,{agentUser:async username=>{masCalls++;return {id:'MAS'+masCalls,matrixUser:`@${username}:company-host.invalid`};}});
    const actor={principal:owner,issuer,subject:'D0OWNER'};
    const buy=async(principal=owner)=>{
      const quote=await repo.purchaseOffer(company,offerId);
      const body={...fixture.request,idempotencyKey:randomUUID(),offerId,offerVersion:Number(quote.version)};
      const response=await shell({...actor,principal},new Request('https://shell.test/company/store',{
        method:'POST',headers:{'X-Atum-Company-Store':'1','Content-Type':'application/json','Idempotency-Key':body.idempotencyKey},body:JSON.stringify(body),
      }),{action:'store-purchases',id:company});
      return {key:body.idempotencyKey,result:await response.json()};
    };
    await expect(buy(member)).rejects.toThrow();expect(masCalls).toBe(0);
    const first=await buy();expect(first.result).toMatchObject({outcome:'purchased',entitlement:null});expect(masCalls).toBe(1);
    const agent=first.result.agentId, computer=randomUUID(), incarnation=randomUUID(), token='l4-runtime';
    const chargeCount=async()=>Number((await client.query("select count(*) n from ledger.operations where principal=$1 and kind='settle_purchase'",[company])).rows[0].n);
    expect(await chargeCount()).toBe(0);
    expect((await buy()).result).toMatchObject({outcome:'already_owned',pending:true});expect(masCalls).toBe(1);
    expect((await client.query('select count(*)::int n from atum_private.company_store_actions where company=$1 and result is not null',[company])).rows[0].n).toBe(2);
    await client.query(`update atum_private.cloud_enrollments set state='active',trust='trusted' where agent=$1;
      `,[agent]);
    await client.query("select atum.agent_runtime_host_register($1,$2,encode(sha256(convert_to('l4-host','UTF8')),'hex'))",[computer,incarnation]);
    await client.query("insert into atum_private.agent_runtime(agent,owner,runtime,generation,state,desired,computer,incarnation) values($1,$2,'hermes',1,'active','running',$3,$4)",[agent,company,computer,incarnation]);
    await client.query("insert into atum_private.agent_runtime_credentials(digest,agent,generation,computer,incarnation,audience,expires_at) values(encode(sha256(convert_to($1,'UTF8')),'hex'),$2,1,$3,$4,'owner',clock_timestamp()+interval '10 minutes')",[token,agent,computer,incarnation]);
    const turn=async()=> (await client.query(`select atum.s2_company_turn($1,cr.room,'$l4',jsonb_build_object(
      'channelId',c.id,'memberPrincipal',a.member,'admissionGeneration',a.generation,'channelGeneration',c.generation,'threadRootEventId','$l4'),'check') result
      from atum_private.company_agent_admissions ad join atum_private.company_channels c on c.id=ad.channel
      join atum_private.company_channel_rooms cr on cr.channel=c.id
      join atum_private.company_channel_admissions a on a.channel=c.id and a.member=$3
      where ad.hire=(select id from atum_private.company_agent_hires where agent=$2)`,[token,agent,member])).rows[0].result;
    await expect(turn()).rejects.toThrow('matrix_denied');
    await client.query("select atum.company_hire_host_ready($1,$2,encode(sha256(convert_to('l4-host','UTF8')),'hex'),$3,$4,1)",[computer,incarnation,company,agent]);
    const container={resolve:()=>({forRequest:()=>service})};
    const settle=ledger.settlePurchase.bind(ledger);
    ledger.settlePurchase=async (...args:Parameters<typeof settle>)=>{
      const settling=await repo.pool.connect();
      try {
        await settling.query('begin');
        // Real settlement, deliberately uncommitted on a separate connection.
        await settling.query('select ledger.settle_purchase($1,$2,$3,$4)',args);
        await client.query("update atum_private.company_agent_hires set created_at=clock_timestamp()-interval '31 minutes' where agent=$1",[agent]);
        expect(await rpc('company_hire_begin',{p_actor:owner,p_company:company,p_offer:offerId,p_request:randomUUID()}))
          .toMatchObject({state:'bound',agentId:agent});
        expect((await client.query('select state from atum_private.company_agent_hires where agent=$1',[agent])).rows[0].state).toBe('preparing');
        await settling.query('commit');
      } finally {await settling.query('rollback');settling.release();}
      await settle(...args); // Replay the committed settlement through the real adapter.
      throw Error('lost settle reply');
    };
    await recoverJob(container as any); // Job retains the outstanding purchase.
    ledger.settlePurchase=settle;
    expect(await chargeCount()).toBe(1);
    await client.query("update atum_store.purchase set created_at=clock_timestamp()-interval '31 minutes' where idempotency_key=$1",[first.key]);
    await client.query("update atum_private.company_agent_hires set created_at=clock_timestamp()-interval '31 minutes' where agent=$1",[agent]);
    // A new key must recover the settled canonical hire before the scheduled
    // sync runs. Platform still has no purchase/paid-through at this boundary.
    expect((await client.query('select purchase,paid_through_at,state from atum_private.company_agent_hires where agent=$1',[agent])).rows[0])
      .toMatchObject({purchase:null,paid_through_at:null,state:'preparing'});
    await client.query("update atum_private.agent_runtime set generation=2,desired='stopped' where agent=$1",[agent]);
    const retry=await buy();
    expect(retry.result).toMatchObject({outcome:'already_owned',agentId:agent});
    expect(masCalls).toBe(1);
    expect((await client.query('select count(*)::int n from atum_private.company_agent_hires where company=$1',[company])).rows[0].n).toBe(1);
    expect((await client.query('select state from atum_private.company_agent_hires where agent=$1',[agent])).rows[0].state).toBe('ready');
    await recoverJob(container as any); // Subsequent scheduled recovery stays idempotent.
    expect(await chargeCount()).toBe(1);
    expect((await client.query('select count(*)::int n from atum_store.entitlement where principal=$1',[company])).rows[0].n).toBe(1);
    const paid=(await client.query('select h.paid_through_at,e.renew_at from atum_private.company_agent_hires h join atum_store.entitlement e on e.id=h.entitlement where h.agent=$1',[agent])).rows[0];
    expect(paid.paid_through_at).toEqual(paid.renew_at);
    await client.query("update atum_private.agent_runtime set generation=1,desired='running' where agent=$1",[agent]);
    expect(await turn()).toMatchObject({state:'checked'});
    expect((await buy()).result).toMatchObject({outcome:'already_owned'});expect(await chargeCount()).toBe(1);
    await client.query("update atum_private.company_agent_hires set paid_through_at=clock_timestamp()-interval '1 second' where agent=$1",[agent]);
    await expect(turn()).rejects.toThrow('matrix_denied');
    await client.query("select atum.company_hire_sync(company,agent,purchase,entitlement,paid_through_at,true) from atum_private.company_agent_hires where agent=$1",[agent]);
    // Permit a new hire after ending; its host never becomes ready.
    await client.query("update atum_store.entitlement set state='revoked' where assistant_id=$1",[agent]);
    const timeout=await buy();expect(timeout.result).toMatchObject({entitlement:null});
    const row=await repo.getPurchase(company,timeout.key);
    await client.query("update atum_store.purchase set created_at=clock_timestamp()-interval '30 minutes' where id=$1",[row.id]);
    await client.query('update atum_private.company_store_actions set result=null,purchase=null where agent=$1',[timeout.result.agentId]);
    await recoverJob(container as any);
    expect(await service.purchaseByKey(company,timeout.key)).toMatchObject({result:{outcome:'refused',code:'delivery_unavailable'}});
    expect(await chargeCount()).toBe(1);
    expect(await ledger.release(row.ledger_hold_id,`store:${row.id}:release`)).toBeTruthy();
    await client.query("update atum_private.company_agent_hires set created_at=clock_timestamp()-interval '31 minutes' where agent=$1",[timeout.result.agentId]);
    const replacement=await buy();
    expect(replacement.result).toMatchObject({outcome:'purchased',entitlement:null});
    expect(replacement.result.agentId).not.toBe(timeout.result.agentId);
    expect((await client.query('select state from atum_private.company_agent_hires where agent=$1',[timeout.result.agentId])).rows[0].state).toBe('ended');
    expect(await chargeCount()).toBe(1);
    expect((await client.query('select count(*)::int n from atum_private.company_agent_hires where company=$1',[company])).rows[0].n).toBe(3);
  } finally {client.release();await repo.pool.end();await (ledger as any).pool.end();}
});
