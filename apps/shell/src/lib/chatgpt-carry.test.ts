import test from 'node:test';
import assert from 'node:assert/strict';
import {chatGptCarry,createCarryRoute} from './chatgpt-carry.ts';
import {openProviderKey} from './provider-connection-custody.ts';
import {bridgeHeader,bridgeVersion,type ConnectionServices} from './connection-device-flow.ts';
const now=Date.now();
const tokens={access_token:`x.${Buffer.from(JSON.stringify({iat:Math.floor(now/1000),exp:Math.floor(now/1000)+3600})).toString('base64url')}.x`,refresh_token:'synthetic-refresh-only'};
const custody={sealingKey:Buffer.alloc(32,7),keyVersion:1};
test('carry validates, seals for the owner, commits once and retries after a lost response',async()=>{
 let state='pending',validations=0,commits=0;
 const api=chatGptCarry({custody,now:()=>now,validate:async()=>{validations++;return true;},rpc:async(name,input)=>{
  if(name==='chatgpt_carry_status')return state;
  commits++;
  assert.deepEqual(JSON.parse(openProviderKey(String(input.p_sealed),custody,'openai_codex','owner')).refresh_token,tokens.refresh_token);
  assert.ok(!JSON.stringify(input).includes(tokens.refresh_token));
  state='migrated';return state;
 }});
 assert.deepEqual(await api.import('owner',tokens),{state:'migrated'});
 assert.deepEqual(await api.import('owner',tokens),{state:'migrated'});
 assert.equal(validations,1);assert.equal(commits,1);
});
test('revoked token refused before custody mutation',async()=>{
 let commits=0;
 const api=chatGptCarry({custody,now:()=>now,validate:async()=>false,rpc:async name=>{
  if(name==='chatgpt_carry_status')return 'pending';commits++;return 'migrated';
 }});
 await assert.rejects(api.import('owner',tokens));assert.equal(commits,0);
});
test('route never echoes a provider error containing tokens, and refuses unauthorized owners',async()=>{
 const services={authenticateOwnerBearer:async()=> 'owner',authorizeOwner:async()=>true,
 carry:{status:async()=> 'pending',import:async()=>{throw new Error(JSON.stringify(tokens));}}} as unknown as ConnectionServices;
 const request=()=>new Request('https://shell/api/connections/openai-codex/carry',{method:'POST',headers:{authorization:'Bearer owner',[bridgeHeader]:bridgeVersion},body:JSON.stringify(tokens)});
 const seen:unknown[]=[];const original=console.error;console.error=(...args)=>{seen.push(args);};
 try {
  const response=await createCarryRoute(services)(request());
  assert.equal(response.status,503);assert.ok(!(await response.text()).includes(tokens.refresh_token));assert.deepEqual(seen,[]);
  services.authorizeOwner=async()=>false;
  assert.equal((await createCarryRoute(services)(request())).status,403);
 } finally {console.error=original;}
});
test('existing cloud connection is never overwritten or revalidated',async()=>{
 const api=chatGptCarry({custody,validate:async()=>{throw new Error('unexpected');},rpc:async()=> 'cloud_connection_exists'});
 assert.deepEqual(await api.import('owner',tokens),{state:'cloud_connection_exists'});
});

test('lost committed import response reconciles status without validating or importing the pair again',async()=>{
 let state='pending',validations=0,commits=0;
 const api=chatGptCarry({custody,now:()=>now,validate:async()=>{validations++;return true;},rpc:async name=>{
  if(name==='chatgpt_carry_status')return state;
  commits++;state='migrated';throw new Error('synthetic lost response');
 }});
 await assert.rejects(api.import('owner',tokens));
 assert.equal(await api.status('owner'),'migrated');
 assert.deepEqual(await api.import('owner',tokens),{state:'migrated'});
 assert.equal(validations,1);assert.equal(commits,1);
});

test('validation transport failure never commits the Mac grant',async()=>{
 let commits=0;
 const api=chatGptCarry({custody,now:()=>now,validate:async()=>{throw Error('synthetic offline');},rpc:async name=>{
  if(name==='chatgpt_carry_status')return 'pending';commits++;return 'migrated';
 }});
 assert.deepEqual(await api.import('owner',tokens),{state:'not_imported'});assert.equal(commits,0);
 assert.equal(await api.status('owner'),'pending');
});

// ── The un-carry route (plan 2026-11-21-self-work §12): fence, drain, persist the Atum selection, revoke ───────────
import {createUncarryRoute} from './chatgpt-carry.ts';
const uncarryRequest=(body:unknown='{}')=>new Request('https://shell/api/connections/openai-codex/uncarry',{method:'POST',
 headers:{authorization:'Bearer owner',[bridgeHeader]:bridgeVersion},body:typeof body==='string'?body:JSON.stringify(body)});
function uncarryServices(answers:Array<Record<string,string>>,status:()=>unknown='pending' as never) {
 const calls:string[]=[];
 const services={authenticateOwnerBearer:async()=> 'owner',authorizeOwner:async()=>true,
  drainAccount:async()=>{calls.push('drain');return true;},resumeAccount:async()=>{calls.push('resume');return true;},
  carry:{status:async()=>{calls.push('status');return typeof status==='function'?status():status;},import:async()=>({}),
   uncarry:async(_owner:string,input:Record<string,unknown>)=>{calls.push(`uncarry:${input.phase}`);return answers.shift();}}} as unknown as ConnectionServices;
 return {services,calls};
}
test('uncarry fences the old writers first, drains, retires, and resumes',async()=>{
 const {services,calls}=uncarryServices([{state:'retiring'},{state:'work'}]);
 const response=await createUncarryRoute(services)(uncarryRequest());
 assert.equal(response.status,200);assert.deepEqual(await response.json(),{state:'work'});
 assert.deepEqual(calls.filter(c=>c!=='status'),['uncarry:fence','drain','uncarry:retire','resume']);
});
test('uncarry resumes the account even when the platform answers busy, and tells the caller to retry',async()=>{
 const {services,calls}=uncarryServices([{state:'retiring'},{state:'busy'}]);
 assert.deepEqual(await (await createUncarryRoute(services)(uncarryRequest())).json(),{state:'busy'});
 assert.deepEqual(calls.filter(c=>c!=='status'),['uncarry:fence','drain','uncarry:retire','resume']);
});
test('uncarry stops before any drain on a conflict, and does nothing at all for an account already in work',async()=>{
 const c=uncarryServices([{state:'conflict'}]);
 assert.deepEqual(await (await createUncarryRoute(c.services)(uncarryRequest({expectedConnectionId:'00000000-0000-4000-8000-000000000009'})))
  .json(),{state:'conflict'});
 assert.ok(!c.calls.includes('drain'));
 const w=uncarryServices([],()=> 'work');
 assert.deepEqual(await (await createUncarryRoute(w.services)(uncarryRequest())).json(),{state:'work'});
 assert.deepEqual(w.calls.filter(x=>x!=='status'),[]);
});
test('uncarry refuses a refused drain without revoking, still resuming',async()=>{
 const {services,calls}=uncarryServices([{state:'retiring'},{state:'work'}]);
 services.drainAccount=async()=>{calls.push('drain');return false;};
 assert.equal((await createUncarryRoute(services)(uncarryRequest())).status,503);
 assert.ok(!calls.includes('uncarry:retire'));assert.ok(calls.includes('resume'));
});
test('uncarry validates its body, its owner and its answer',async()=>{
 const base=()=>uncarryServices([{state:'retiring'},{state:'work'}]).services;
 assert.equal((await createUncarryRoute(base())(uncarryRequest({note:'x'}))).status,400);
 assert.equal((await createUncarryRoute(base())(uncarryRequest({expectedConnectionId:'nope'}))).status,400);
 assert.equal((await createUncarryRoute(base())(uncarryRequest({phase:'retire'}))).status,400);
 const denied=base();denied.authorizeOwner=async()=>false;
 assert.equal((await createUncarryRoute(denied)(uncarryRequest())).status,403);
 const none=base();(none as unknown as {carry:{uncarry?:unknown}}).carry.uncarry=undefined;
 assert.equal((await createUncarryRoute(none)(uncarryRequest())).status,503);
 const api=chatGptCarry({custody,validate:async()=>true,rpc:async()=>({state:'surprise'})});
 await assert.rejects(api.uncarry('owner',{}));
 const rpcSeen:unknown[]=[];
 const real=chatGptCarry({custody,validate:async()=>true,rpc:async(name,input)=>{rpcSeen.push([name,input]);return {state:'work',revoked:true,selections:2};}});
 assert.deepEqual(await real.uncarry('owner',{phase:'retire'}),{state:'work'});
 assert.deepEqual(rpcSeen,[['chatgpt_uncarry',{p_owner:'owner',p_input:{phase:'retire'}}]]);
});
