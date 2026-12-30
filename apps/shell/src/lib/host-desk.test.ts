import test from 'node:test';
import assert from 'node:assert/strict';
import {createDeskRoute, trustedDeskResolver} from './host-desk.ts';
import {BoundaryError, bridgeHeader, bridgeVersion, type ConnectionServices} from './connection-device-flow.ts';
const owner='11111111-1111-4111-8111-111111111111',agent='22222222-2222-4222-8222-222222222222';
const binding={owner,agent,runtime:'hermes',computer:owner,incarnation:agent,generation:2,state:'active',desired:'stopped',audience:'owner'};
const memory={read:'memory',enabled:{memory:true,user:true},notes:['[redacted]'],aboutYou:[],modifiedAt:123,truncated:false};
function fixture(){
 const calls:unknown[]=[];
 const services={authenticateOwnerBearer:async()=>owner,authorizeOwner:async()=>true,
 resolveDesk:trustedDeskResolver(async()=>binding,async()=>[{computer:owner,incarnation:agent,owners:[owner]}]),
 admitDesk:async()=>true,desk:async(target:unknown)=>{calls.push(target);return Response.json(memory,{headers:{[bridgeHeader]:bridgeVersion}});}};
 const run=()=>createDeskRoute(services as unknown as ConnectionServices);
 const request=(body:unknown={agent,read:'memory'},auth=true)=>new Request('https://shell.test/api/host/desk',{method:'POST',headers:{[bridgeHeader]:bridgeVersion,...(auth?{authorization:'Bearer synthetic'}:{})},body:JSON.stringify(body)});
 return {services,calls,run,request};
}
test('owner-scoped sleeping-agent read preserves redacted entries and no-store',async()=>{
 const f=fixture(),response=await f.run()(f.request());assert.equal(response.status,200);assert.deepEqual(await response.json(),memory);
 assert.equal(response.headers.get('cache-control'),'no-store');assert.equal(f.calls.length,1);
 const target=f.calls[0] as Record<string,unknown>;assert.equal(target.owner,owner);assert.equal(target.generation,2);
});
for(const [name,change] of Object.entries({owner:{owner:agent},agent:{agent:owner},runtime:{runtime:'legacy'},host:{computer:agent},incarnation:{incarnation:owner},generation:{generation:-1}})){
 test(`refuses wrong ${name}`,async()=>{const f=fixture();f.services.resolveDesk=trustedDeskResolver(async()=>({...binding,...change}),async()=>[{computer:owner,incarnation:agent,owners:[owner]}]);assert.equal((await f.run()(f.request())).status,403);assert.equal(f.calls.length,0);});
}
test('moving fence is 409',async()=>{const f=fixture();f.services.resolveDesk=trustedDeskResolver(async()=>({...binding,state:'moving'}),async()=>[{computer:owner,incarnation:agent,owners:[owner]}]);assert.equal((await f.run()(f.request())).status,409);});
test('body owner is never authority; exact-key rejection prevents forwarding',async()=>{const f=fixture();assert.equal((await f.run()(f.request({agent,read:'memory',owner:agent}))).status,400);assert.equal(f.calls.length,0);});
test('unauthenticated and invalid bearer are refused',async()=>{const f=fixture();assert.equal((await f.run()(f.request(undefined,false))).status,401);f.services.authenticateOwnerBearer=async()=>{throw new BoundaryError(401);};assert.equal((await f.run()(f.request())).status,401);});
test('oversize/malformed/version-mismatched replies fail closed',async()=>{
 for(const response of [Response.json({...memory,notes:['x'.repeat(65536)]},{headers:{[bridgeHeader]:bridgeVersion}}),Response.json({...memory,secret:'no'},{headers:{[bridgeHeader]:bridgeVersion}}),Response.json(memory)]){
 const f=fixture();f.services.desk=async()=>response;assert.equal((await f.run()(f.request())).status,503);}
});
test('G14 errors map only documented statuses without leaking content',async()=>{for(const status of [400,401,403,404,409,500,503]){const f=fixture();f.services.desk=async()=>Response.json({error:'private detail'},{status,headers:{[bridgeHeader]:bridgeVersion}});const response=await f.run()(f.request());assert.equal(response.status,[403,404,409].includes(status)?status:503);assert.ok(!(await response.text()).includes('private detail'));}});
test('rate refusal avoids host call',async()=>{const f=fixture();f.services.admitDesk=async()=>false;assert.equal((await f.run()(f.request())).status,429);assert.equal(f.calls.length,0);});
test('unsafe paths and paths on other reads are refused',async()=>{for(const body of [{agent,read:'memory',path:'work'},{agent,read:'files',path:'../secret'},{agent,read:'files',path:'/etc'},{agent,read:'files',path:'work/../secret'}]){const f=fixture();assert.equal((await f.run()(f.request(body))).status,400);}});
test('files and schedule happy responses are validated and passed through',async()=>{
 for(const [input,value] of [
 [{agent,read:'files',path:'work/reports'},{read:'files',root:'work',path:'reports',rows:[{name:'link',kind:'link',size:0,modifiedAt:123}],truncated:true}],
 [{agent,read:'schedule'},{read:'schedule',observedAt:123,jobs:[],truncated:false}],
 ] as const){const f=fixture();f.services.desk=async()=>Response.json(value,{headers:{[bridgeHeader]:bridgeVersion}});const response=await f.run()(f.request(input));assert.equal(response.status,200);assert.deepEqual(await response.json(),value);}
});
test('wrong read/root/path, broken JSON, host refusal and unavailable rate source fail closed',async()=>{
 for(const value of [memory,{read:'files',root:'home',path:'reports',rows:[],truncated:false},{read:'files',root:'work',path:'other',rows:[],truncated:false}]){const f=fixture();f.services.desk=async()=>Response.json(value,{headers:{[bridgeHeader]:bridgeVersion}});assert.equal((await f.run()(f.request({agent,read:'files',path:'work/reports'}))).status,503);}
 const f=fixture();f.services.desk=async()=>new Response('{bad',{headers:{[bridgeHeader]:bridgeVersion}});assert.equal((await f.run()(f.request())).status,503);
 f.services.desk=async()=>{throw Error('private socket detail');};assert.equal((await f.run()(f.request())).status,503);
 f.services.admitDesk=async()=>{throw Error('private DB detail');};assert.equal((await f.run()(f.request())).status,503);
});
