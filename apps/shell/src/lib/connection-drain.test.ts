import test from 'node:test';
import assert from 'node:assert/strict';
import * as drain from './connection-startup.ts';
for(const scenario of ['slow','partial','silent','failed'] as const){
 test(`durable drain ${scenario} waits or terminates within its overall bound`,async()=>{
  const wait=(drain as unknown as {waitForAccountDrain:Function}).waitForAccountDrain;
  assert.equal(typeof wait,'function');
  let time=0;const calls:string[]=[];
  const control=async(action:string)=>{calls.push(action);return {requestId:'request',resume_requested:false,state:action==='drain/timeout'?'timed_out':scenario==='failed'?'failed':scenario==='slow'&&time>=20?'drained':'pending'};};
  const result=await wait(control,'owner','request',{timeoutMs:30,pollMs:10,now:()=>time,sleep:async(ms:number)=>{time+=ms;}});
  assert.equal(result,scenario==='slow');assert.ok(time<=30);
  assert.equal(calls.includes('drain/timeout'),['silent','partial'].includes(scenario));
 });
}

test('a delayed HTTP reply cannot authorize mutation after the overall bound',async()=>{
 let time=0;const calls:string[]=[];
 const control=async(action:string)=>{calls.push(action);time=31;return {requestId:'request',resume_requested:false,state:'drained'};};
 assert.equal(await drain.waitForAccountDrain(control,'owner','request',{timeoutMs:30,pollMs:10,now:()=>time,sleep:async()=>{}}),false);
 assert.ok(calls.includes('drain/timeout'));
});

for(const scenario of ['released','foreign_receipt'] as const){
 test(`a ${scenario} receipt cannot authorize custody mutation`,async()=>{
  const control=async()=>({requestId:scenario==='foreign_receipt'?'other':'request',state:'drained',resume_requested:scenario==='released'});
  assert.equal(await drain.waitForAccountDrain(control,'owner','request'),false);
 });
}

test('sync drain bound clamps to <= 75s to stay safely under Cloudflare 100s HTTP 524 limit',async()=>{
 let time=0;const calls:string[]=[];
 const control=async(action:string,_body:unknown,timeout=30_000)=>{
  calls.push(action);
  if(action==='drain/timeout') time+=timeout;
  return {requestId:'request',resume_requested:false,state:action==='drain/timeout'?'timed_out':'pending'};
 };
 const result=await drain.waitForAccountDrain(control,'owner','request',{timeoutMs:900_000,pollMs:15_000,now:()=>time,sleep:async(ms:number)=>{time+=ms;}});
 assert.equal(result,false);
 assert.equal(time,drain.MAX_SYNC_DRAIN_TIMEOUT_MS);
 assert.ok(drain.MAX_SYNC_DRAIN_TIMEOUT_MS<=75_000);
 assert.ok(calls.includes('drain/timeout'));
});
