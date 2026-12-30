import test from 'node:test';
import assert from 'node:assert/strict';
import {agentControlBucket, createAgentControlRoute, trustedAgentControlResolver, AGENT_CONTROL_LIMIT, AGENT_CONTROL_WINDOW_SECONDS} from './host-agent-control.ts';
import {createDeskRoute} from './host-desk.ts';
import {BoundaryError, bridgeHeader, bridgeVersion, type ConnectionServices} from './connection-device-flow.ts';
import type {HostAgentControlRequest} from '@atum/protocol';
const owner='11111111-1111-4111-8111-111111111111',agent='22222222-2222-4222-8222-222222222222';
const binding={owner,agent,runtime:'hermes',computer:owner,incarnation:agent,generation:2,state:'active',desired:'stopped',audience:'owner'};
const memory={action:'pause',changed:1};
function fixture(){
 const calls:unknown[]=[];
 const services={authenticateOwnerBearer:async()=>owner,authorizeOwner:async()=>true,
 resolveAgentControl:trustedAgentControlResolver(async()=>binding,async()=>[{computer:owner,incarnation:agent,owners:[owner]}]),
 admitAgentControl:async(_owner:string,_input:HostAgentControlRequest)=>true,agentControl:async(target:unknown)=>{calls.push(target);return Response.json(memory,{headers:{[bridgeHeader]:bridgeVersion}});}};
 const run=()=>createAgentControlRoute(services as unknown as ConnectionServices);
 const request=(body:unknown={agent,action:'pause'},auth=true)=>new Request('https://shell.test/api/host/agent-control',{method:'POST',headers:{[bridgeHeader]:bridgeVersion,...(auth?{authorization:'Bearer synthetic'}:{})},body:JSON.stringify(body)});
 return {services,calls,run,request};
}
test('owner-scoped control returns count and no-store',async()=>{
 const f=fixture(),response=await f.run()(f.request());assert.equal(response.status,200);assert.deepEqual(await response.json(),memory);
 assert.equal(response.headers.get('cache-control'),'no-store');assert.equal(f.calls.length,1);
 const target=f.calls[0] as Record<string,unknown>;assert.equal(target.owner,owner);assert.equal(target.generation,2);
});
for(const [name,change] of Object.entries({owner:{owner:agent},agent:{agent:owner},runtime:{runtime:'legacy'},host:{computer:agent},incarnation:{incarnation:owner},generation:{generation:-1}})){
 test(`refuses wrong ${name}`,async()=>{const f=fixture();f.services.resolveAgentControl=trustedAgentControlResolver(async()=>({...binding,...change}),async()=>[{computer:owner,incarnation:agent,owners:[owner]}]);assert.equal((await f.run()(f.request())).status,403);assert.equal(f.calls.length,0);});
}
test('moving fence is 409',async()=>{const f=fixture();f.services.resolveAgentControl=trustedAgentControlResolver(async()=>({...binding,state:'moving'}),async()=>[{computer:owner,incarnation:agent,owners:[owner]}]);assert.equal((await f.run()(f.request())).status,409);});
test('body owner is never authority; exact-key rejection prevents forwarding',async()=>{const f=fixture();assert.equal((await f.run()(f.request({agent,action:'pause',owner:agent}))).status,400);assert.equal(f.calls.length,0);});
test('unauthenticated and invalid bearer are refused',async()=>{const f=fixture();assert.equal((await f.run()(f.request(undefined,false))).status,401);f.services.authenticateOwnerBearer=async()=>{throw new BoundaryError(401);};assert.equal((await f.run()(f.request())).status,401);});
test('routine requires exact job and rejects unknown keys',async()=>{for(const body of [{agent,action:'routine_on'},{agent,action:'pause',job:'j'},{agent,action:'routine_off',job:'j',owner}]){const f=fixture();assert.equal((await f.run()(f.request(body))).status,400);}});
test('control admission refusal avoids mutation',async()=>{const f=fixture();f.services.admitAgentControl=async()=>false;assert.equal((await f.run()(f.request())).status,429);assert.equal(f.calls.length,0);});
test('routine action and response checked',async()=>{const f=fixture();assert.equal((await f.run()(f.request({agent,action:'routine_on',job:'j'}))).status,503);});
test('all four actions admit through their own control target and preserve the exact contract',async()=>{
 for(const action of ['pause','resume','routine_on','routine_off'] as const){
  const f=fixture(),input={agent,action,...(action.startsWith('routine_')?{job:'j'}:{})};
  f.services.admitAgentControl=async(...args:unknown[])=>{assert.deepEqual(args,[owner,input]);return true;};
  f.services.agentControl=async target=>{f.calls.push(target);return Response.json({action,changed:0},{headers:{[bridgeHeader]:bridgeVersion}});};
  const response=await f.run()(f.request(input));assert.equal(response.status,200);assert.deepEqual(await response.json(),{action,changed:0});
 }
});
test('control keys are per action and job, bounded, and never a desk read key',async()=>{
 const keys=[
  agentControlBucket(owner,{agent,action:'pause'}),agentControlBucket(owner,{agent,action:'resume'}),
  agentControlBucket(owner,{agent,action:'routine_on',job:'j'}),agentControlBucket(owner,{agent,action:'routine_on',job:'k'}),
  agentControlBucket(owner,{agent,action:'routine_off',job:'j'}),
 ];
 assert.equal(new Set(keys).size,keys.length);
 for(const read of ['schedule','memory','files']) assert.ok(!keys.includes(`host-desk:${owner}:${agent}:${read}`));
 for(const key of [...keys,agentControlBucket(owner,{agent,action:'routine_on',job:'x'.repeat(512)})]){
  assert.ok(key.startsWith('host-agent-control:'),key);
  assert.ok(!/[\u0000-\u001f]/u.test(key));
  assert.ok(key.length<=256,String(key.length)); // native job ids reach 512; the stored bucket column caps at 256.
 }
 assert.equal(agentControlBucket(owner,{agent,action:'pause'}),agentControlBucket(owner,{agent,action:'pause'}));
 assert.notEqual(agentControlBucket(owner,{agent,action:'pause'}),agentControlBucket(agent,{agent,action:'pause'}));
});
/** One transient store holding both primitives: 0471's strict read cooldown and the generic
 *  fixed-window counter behind control admission. The real SQL is proven in
 *  scripts/host-desk/admission.test.mjs; this pins the route seam. */
function sharedStore(){
 const reads=new Map<string,number>(),controls=new Map<string,{window:number;count:number}>();
 const admitDesk=async(o:string,input:{agent:string;read:string})=>{
  const key=`host-desk:${o}:${input.agent}:${input.read}`,at=reads.get(key);
  if(at!==undefined && Date.now()-at<10_000) return false;
  reads.set(key,Date.now());return true;
 };
 const admitAgentControl=async(o:string,input:Parameters<typeof agentControlBucket>[1])=>{
  const key=agentControlBucket(o,input),window=Math.floor(Date.now()/(AGENT_CONTROL_WINDOW_SECONDS*1000)),seen=controls.get(key);
  const next=!seen || seen.window!==window ? {window,count:1} : {window,count:seen.count+1};
  controls.set(key,next);return next.count<=AGENT_CONTROL_LIMIT;
 };
 return {admitDesk,admitAgentControl,reads,control:(key:string)=>controls.get(key)};
}
test('a desk schedule read then a control is not rate limited',async()=>{
 const store=sharedStore();
 const deskServices={authenticateOwnerBearer:async()=>owner,authorizeOwner:async()=>true,
  resolveDesk:async(o:string,input:unknown)=>({owner:o,...(input as object),requestId:'r',computer:owner,incarnation:agent,generation:2}),
  admitDesk:store.admitDesk,
  desk:async()=>Response.json({read:'schedule',observedAt:0,jobs:[],truncated:false},{headers:{[bridgeHeader]:bridgeVersion}})};
 const control=fixture();control.services.admitAgentControl=store.admitAgentControl;
 const read=await createDeskRoute(deskServices as unknown as ConnectionServices)(new Request('https://shell.test/api/host/desk',{method:'POST',headers:{[bridgeHeader]:bridgeVersion,authorization:'Bearer synthetic'},body:JSON.stringify({agent,read:'schedule'})}));
 assert.equal(read.status,200);
 // A second identical read inside the cooldown is still refused: reads keep their own strict limit.
 const repeat=await createDeskRoute(deskServices as unknown as ConnectionServices)(new Request('https://shell.test/api/host/desk',{method:'POST',headers:{[bridgeHeader]:bridgeVersion,authorization:'Bearer synthetic'},body:JSON.stringify({agent,read:'schedule'})}));
 assert.equal(repeat.status,429);
 for(const action of ['pause','resume'] as const){
  const input={agent,action};
  control.services.agentControl=async()=>Response.json({action,changed:1},{headers:{[bridgeHeader]:bridgeVersion}});
  assert.equal((await control.run()(control.request(input))).status,200);
 }
 control.services.agentControl=async()=>Response.json({action:'routine_off',changed:1},{headers:{[bridgeHeader]:bridgeVersion}});
 for(const job of ['j','k']) assert.equal((await control.run()(control.request({agent,action:'routine_off',job}))).status,200);
});
test('a control flood is still limited',async()=>{
 const store=sharedStore(),control=fixture();
 control.services.admitAgentControl=store.admitAgentControl;
 control.services.agentControl=async()=>Response.json({action:'pause',changed:0},{headers:{[bridgeHeader]:bridgeVersion}});
 const statuses:number[]=[];
 for(let n=0;n<AGENT_CONTROL_LIMIT+2;n++) statuses.push((await control.run()(control.request())).status);
 assert.deepEqual(statuses,[...Array(AGENT_CONTROL_LIMIT).fill(200),429,429]);
});
test('bad host responses and status are bounded and sanitized',async()=>{
 for(const response of [Response.json({action:'pause',changed:-1},{headers:{[bridgeHeader]:bridgeVersion}}),Response.json({action:'resume',changed:1},{headers:{[bridgeHeader]:bridgeVersion}}),Response.json({action:'pause',changed:1,secret:'private'},{headers:{[bridgeHeader]:bridgeVersion}}),Response.json({action:'pause',changed:1}),new Response('x'.repeat(65537),{headers:{[bridgeHeader]:bridgeVersion,'content-type':'application/json'}})]){
  const f=fixture();f.services.agentControl=async()=>response;assert.equal((await f.run()(f.request())).status,503);
 }
 for(const status of [403,404,409,500]){const f=fixture();f.services.agentControl=async()=>Response.json({error:'private'},{status,headers:{[bridgeHeader]:bridgeVersion}});const response=await f.run()(f.request());assert.equal(response.status,status===500?503:status);assert.ok(!(await response.text()).includes('private'));}
});

test('editor forwards a native short job ID with the exact revision and checks the returned ID', async () => {
 const f = fixture();
 const command = {operation:'update',routineId:'12ab34cd56ef',expectedRevision:45,title:'Agent brief',
  instruction:'Summarize recent work.',schedule:null,timezone:'UTC',enabled:true,notifications:false};
 const {operation,expectedRevision,routineId,...definition} = command;
 const routine = {...definition,id:routineId,revision:46,schedule:{kind:'interval'},nextRunAt:null,lastRun:null};
 f.services.agentControl=async target=>{
  f.calls.push(target);
  return Response.json({action:'routine_editor',routine},{headers:{[bridgeHeader]:bridgeVersion}});
 };
 const input = {agent,action:'routine_editor',command};
 assert.equal((await f.run()(f.request({...input,command:{...command,expectedRevision:0}}))).status,400);
 const result = await f.run()(f.request(input));
 assert.equal(result.status,200);
 assert.deepEqual((f.calls[0] as {command:unknown}).command,command);
 assert.deepEqual((await result.json()).routine,routine);
 routine.id = 'another';
 assert.equal((await f.run()(f.request(input))).status,503);
});
