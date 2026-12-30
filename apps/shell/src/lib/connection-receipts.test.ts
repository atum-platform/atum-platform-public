import test from 'node:test';
import assert from 'node:assert/strict';
import { durableConnectionReceipts, connectionStatus } from './connection-receipts.ts';
import { BoundaryError } from './connection-device-flow.ts';
const owner = '00000000-0000-4000-8000-000000000001';
const key = `connect:${owner}:00000000-0000-4000-8000-000000000002`;
const custody = {sealingKey:Buffer.alloc(32,7),keyVersion:1};
test('receipt claims commit before work and completion stores ciphertext only', async()=>{
 const calls: Array<{name:string,input:Record<string,unknown>}> = [];
 const store = durableConnectionReceipts(async(name,input)=>{
  calls.push({name,input}); return input.p_action === 'claim' ? {state:'claimed',attempt:'a'} : true;
 },custody);
 let worked = false;
 const result = await store.execute(key,'hash',async()=>{
  assert.equal(calls[0]?.input.p_action,'claim'); worked=true; return {ticket:'synthetic-ticket'};
 });
 assert.equal(worked,true); assert.deepEqual(result,{ticket:'synthetic-ticket'});
 assert.equal(JSON.stringify(calls).includes('synthetic-ticket'),false);
});
test('pending or ambiguous receipt cannot repeat exchange',async()=>{
 const store=durableConnectionReceipts(async()=>({state:'pending'}),custody);
 await assert.rejects(store.execute(key,'hash',async()=>{throw Error('must not run');}),BoundaryError);
});
test('completed replay opens owner-bound ciphertext without work',async()=>{
 let sealed:unknown;
 const first=durableConnectionReceipts(async(_name,input)=>{
  if(input.p_action==='claim')return {state:'claimed',attempt:'a'};
  sealed=input.p_sealed;return true;
 },custody);
 await first.execute(key,'hash',async()=>({connection_id:'fixture'}));
 const replay=durableConnectionReceipts(async()=>({state:'completed',sealed}),custody);
 assert.deepEqual(await replay.execute(key,'hash',async()=>{throw Error('repeated');}),{connection_id:'fixture'});
});
test('failed completion remains unavailable and never reports success',async()=>{
 const store=durableConnectionReceipts(async(_name,input)=>input.p_action==='claim'?{state:'claimed',attempt:'a'}:false,custody);
 await assert.rejects(store.execute(key,'hash',async()=>({ok:true})),BoundaryError);
});
test('status projects safe fields and refuses malformed/error-as-empty',async()=>{
 assert.deepEqual(connectionStatus({state:'connected',connection_id:'fixture',revision:3,secret:'hidden'}),
 {state:'connected',connection_id:'fixture',revision:3});
 for(const value of [null,{}, {state:'connected',revision:-1}])assert.throws(()=>connectionStatus(value),BoundaryError);
});
test('failed lifecycle work commits terminal failure and never leaves account pending',async()=>{
 const actions:unknown[]=[];
 const store=durableConnectionReceipts(async(_name,input)=>{
  actions.push(input.p_action);return input.p_action==='claim'?{state:'claimed',attempt:'a'}:true;
 },custody);
 await assert.rejects(store.execute(key,'hash',async()=>{throw new BoundaryError(503);}));
 assert.deepEqual(actions,['claim','fail']);
});
