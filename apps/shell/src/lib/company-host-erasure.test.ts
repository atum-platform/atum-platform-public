import assert from 'node:assert/strict';
import test from 'node:test';
import {createHash} from 'node:crypto';
import {companyHostRoute} from './company-host.ts';
import {CompanyHostRequestSchema} from '@atum/protocol/company-host';
import {hostBinding} from '../../../../spec/company-host/fixtures.ts';
const operationId='39000000-0000-4000-8000-000000000001';
const witness={profile:'atum.company-erasure-witness/1',operation_id:operationId,
  scope:{kind:'pair',company_id:hostBinding.owner,pair_id:operationId,incarnation:1},
  runtime:{host_id:hostBinding.computer,runtime_generation:1,agent_id:hostBinding.agent},
  items:[],complete:false,issued_at:'2026-11-13T00:00:00Z'};
function fixture({ s2 = false, dynamicOnly = false, removeOwnerAfterSql = false } = {}){
  let calls=0,revoked=false,responseOverride:unknown;
  const lookups: Array<boolean | undefined> = [];
  const route=companyHostRoute({
    companyS2RuntimeEnabled: () => s2,
    enrollments: async runtime => {
      lookups.push(runtime);
      return revoked || runtime !== dynamicOnly ? [] : [{computer:hostBinding.computer,incarnation:hostBinding.incarnation,
        owners:removeOwnerAfterSql && calls ? [] : [hostBinding.owner],digest:createHash('sha256').update('host-secret').digest('hex')}];
    },
    verifyEvidence:async()=>({}),rpc:async(name,args)=>{
      assert.equal(name,'company_host_erasure');calls++;
      if(responseOverride!==undefined)return responseOverride;
      return {profile:'atum.company-erasure-witness/1',operationId,witnessDigest:createHash('sha256').update(args.p_canonical as string).digest('hex'),
        inventoryRevision:1,physicalIncarnation:hostBinding.incarnation,localCleanup:true};
    }});
  const input={profile:'atum.company-host/1',operationId,effectId:operationId,call:{operation:'erasure.witness',
    payload:{witness,physicalIncarnation:hostBinding.incarnation,inventoryRevision:1}}};
  const send=(value:unknown=input,overrides:Record<string,string>={})=>route(new Request('https://shell.invalid/api/matrix/v1/cloud/host/company',{
    method:'POST',headers:{'content-type':'application/json','x-atum-host-bridge-contract':'atum.s2.host-bridge/1.0.0',
      'x-atum-company-host':'1',authorization:'Bearer host-secret','x-atum-computer':hostBinding.computer,
      'x-atum-incarnation':hostBinding.incarnation,...overrides},body:JSON.stringify(value)}));
  return {send,input,lookups,calls:()=>calls,revoke:()=>{revoked=true},respond:(value:unknown)=>{responseOverride=value}};
}
test('erasure checks runtime enrollment before and after SQL only with S2 enabled', async () => {
  const disabled = fixture({ dynamicOnly: true });
  assert.equal((await disabled.send()).status, 403);
  assert.deepEqual(disabled.lookups, [false]);
  assert.equal(disabled.calls(), 0);
  const enabled = fixture({ s2: true, dynamicOnly: true });
  assert.equal((await enabled.send()).status, 200);
  assert.deepEqual(enabled.lookups, [false, true, false, true]);
});
test('erasure refuses the witness receipt if runtime placement loses the company during SQL', async () => {
  const f = fixture({ s2: true, dynamicOnly: true, removeOwnerAfterSql: true });
  assert.equal((await f.send()).status, 403);
  assert.equal(f.calls(), 1);
});
test('runtime-only hosts can acknowledge local cleanup without a process credential', async () => {
  const f = fixture({ s2: true, dynamicOnly: true });
  const input = { ...f.input, call: { operation: 'erasure.local_cleanup', payload: {
    witnessOperationId: operationId, physicalIncarnation: hostBinding.incarnation, inventoryRevision: 1,
  } } };
  f.respond({ profile: 'atum.company-erasure-witness/1', operationId, witnessDigest: 'a'.repeat(64),
    inventoryRevision: 1, physicalIncarnation: hostBinding.incarnation, localCleanup: true });
  assert.equal((await f.send(input)).status, 200);
  assert.deepEqual(f.lookups, [false, true, false, true]);
});
test('host witness uses independent authority and stable canonical digest',async()=>{
  const f=fixture(),first=await f.send();assert.equal(first.status,200);
  assert.equal(first.headers.get('cache-control'),'no-store');
  const receipt=await first.json(),reordered={...witness,runtime:Object.fromEntries(Object.entries(witness.runtime).reverse())};
  const replay=await f.send({...f.input,call:{...f.input.call,payload:{...f.input.call.payload,witness:reordered}}});
  assert.deepEqual(await replay.json(),receipt);assert.equal(f.calls(),2);
});
test('forged, revoked, wrong-incarnation and process authority refuse before SQL',async()=>{
  for(const headers of [{authorization:'Bearer forged'},{'x-atum-incarnation':operationId},
    {authorization:'Bearer process-secret'},{'x-atum-runtime-credential':'revoked-runtime'}]){
    const f=fixture();assert.equal((await f.send(f.input,headers)).status,403);assert.equal(f.calls(),0);
  }
  const f=fixture();f.revoke();assert.equal((await f.send()).status,403);assert.equal(f.calls(),0);
});
test('closed D0 process schema and closed witness envelope reject extensions',async()=>{
  const f=fixture();assert.equal(CompanyHostRequestSchema.safeParse(f.input).success,false);
  for(const value of [{...f.input,binding:hostBinding},{...f.input,effectId:hostBinding.agent},
    {...f.input,call:{...f.input.call,payload:{...f.input.call.payload,witness:{...witness,extra:true}}}}])
    assert.equal((await f.send(value)).status,400);
});
test('cleanup acknowledgement is host-only',async()=>{
  const f=fixture(),input={...f.input,call:{operation:'erasure.local_cleanup',payload:{witnessOperationId:operationId,
    physicalIncarnation:hostBinding.incarnation,inventoryRevision:1}}};
  assert.equal((await f.send(input,{authorization:'Bearer process-secret'})).status,403);
  assert.equal((await f.send(input,{'x-atum-runtime-credential':'old'})).status,403);
});

test('unknown, malformed and mismatched receipts never ACK',async()=>{
  for(const response of [{},{complete:true},{profile:'atum.company-erasure-witness/1',operationId,
    witnessDigest:'a'.repeat(64),inventoryRevision:1,physicalIncarnation:hostBinding.incarnation,localCleanup:true}]){
    const f=fixture();f.respond(response);assert.equal((await f.send()).status,503);
  }
});
