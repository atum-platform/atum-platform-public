import {test} from 'node:test';
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {authenticateSupervisor} from './connection-mint.ts';
import {bridgeHeader,bridgeVersion} from './connection-device-flow.ts';
const owner='00000000-0000-4000-8000-000000000001';
const computer='00000000-0000-4000-8000-000000000002';
const incarnation='00000000-0000-4000-8000-000000000003';
const agent='00000000-0000-4000-8000-000000000004';
const digest=createHash('sha256').update('synthetic-host-secret').digest('hex');
const binding={owner,agent,computer,incarnation,generation:4,audience:'owner',desired:'running',runtime:'hermes',state:'active'};
const enrollment={computer,incarnation,digest,owners:[owner]};
const request=(headers:Record<string,string>={})=>new Request('https://shell.test/mint',{method:'POST',headers:{
 [bridgeHeader]:bridgeVersion,authorization:'Bearer synthetic-host-secret',
 'X-Atum-Computer':computer,'X-Atum-Incarnation':incarnation,'X-Atum-Runtime-Credential':'synthetic-runtime',...headers}});

test('supervisor auth derives account and runtime epoch from both verified credentials',async()=>{
 let calls=0;
 const auth=authenticateSupervisor({enrollments:async()=>[enrollment],checkRuntime:async token=>{
  assert.equal(token,'synthetic-runtime');calls++;return binding;}});
 assert.deepEqual(await auth(request()),{owner,agent,computer,incarnation,generation:4,audience:'owner'});
 assert.equal(calls,1);
});
for(const changed of [{owner:agent},{generation:-1},{computer:agent},{incarnation:agent},{runtime:'other'},{state:'stopped'},{desired:'stopped'}]) {
 test(`supervisor auth refuses mismatched or stale runtime ${Object.keys(changed)[0]}`,async()=>{
  const auth=authenticateSupervisor({enrollments:async()=>[enrollment],checkRuntime:async()=>({...binding,...changed})});
  await assert.rejects(auth(request()));
 });
}
test('process bearer cannot authenticate as host and runtime check is never reached',async()=>{
 let calls=0;
 const auth=authenticateSupervisor({enrollments:async()=>[enrollment],checkRuntime:async()=>{calls++;return binding;}});
 await assert.rejects(auth(request({authorization:'Bearer synthetic-process'})));assert.equal(calls,0);
 await assert.rejects(auth(request({'X-Atum-Incarnation':agent})));assert.equal(calls,0);
});
test('private BorrowedTokenPull body authenticates via host snapshot without runtime bearer',async()=>{
 const req=new Request('https://shell.test/mint',{method:'POST',headers:{[bridgeHeader]:bridgeVersion,
  authorization:'Bearer synthetic-host-secret','X-Atum-Computer':computer,'X-Atum-Incarnation':incarnation},
  body:JSON.stringify({owner,agent,computer,incarnation,generation:4})});
 const auth=authenticateSupervisor({enrollments:async()=>[enrollment],checkRuntime:async()=>{throw Error('no process bearer');},
  checkBinding:async(host,body)=>{assert.deepEqual(host,enrollment);assert.equal(body.generation,4);return binding;}});
 assert.deepEqual(await auth(req),{owner,agent,computer,incarnation,generation:4,audience:'owner'});
});
