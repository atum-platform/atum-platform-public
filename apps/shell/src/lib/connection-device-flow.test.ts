import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createConnectionRoutes, bridgeHeader, bridgeVersion, BoundaryError } from './connection-device-flow.ts';
import { trustedStopResolver } from './connection-source.ts';
import { createMintRoute } from './connection-mint.ts';
import type { ConnectionServices } from './connection-device-flow.ts';

const owner = '00000000-0000-4000-8000-000000000001';
const agent = '00000000-0000-4000-8000-000000000002';
const requestId = '00000000-0000-4000-8000-000000000003';
const custody = { sealingKey: Buffer.alloc(32, 7), keyVersion: 1 };
const authority = { owner, agent, audience: 'owner', generation: 4, computer: agent, incarnation: requestId };
const jwt = `header.${Buffer.from(JSON.stringify({iat:1,exp:4000000000})).toString('base64url')}.signature`;
function fixture() {
  const calls: string[] = [];
  const receipts = new Map<string, {fingerprint:string; result?:unknown; failed?:boolean}>();
  let valid = true;
  const services: ConnectionServices = {
    resumeAccount:async()=>true,
    authorizeOwner:async()=>true,
    oauth: { custody, authorizeComputer: async () => valid,
      tokenEndpoint: async () => { calls.push('refresh'); return Response.json({access_token:jwt,refresh_token:'synthetic'}); },
      rpc: async name => { calls.push(name); return name === 'provider_oauth_connect' ? agent : {state:'disconnected'}; } },
    authenticateOwner: async request => {
      if (request.headers.has('authorization')) throw new BoundaryError(401);
      if (request.headers.get('origin') !== 'https://shell.test') throw new BoundaryError(403);
      return owner;
    },
    authenticateSupervisor: async () => authority,
    authorizeRuntime: async () => valid,
    receipts: { execute: async (key, fingerprint, work, options) => {
      const prior = receipts.get(key);
      if (prior) {
        if (prior.fingerprint !== fingerprint) throw new BoundaryError(409);
        if (prior.failed && !options?.retryFailed) throw new BoundaryError(503);
        if (!prior.failed) return prior.result;
      }
      const row = {fingerprint,failed:true,result:undefined as unknown}; receipts.set(key,row);
      try { row.result = await work(); }
      catch (error) {
        if (error instanceof BoundaryError && error.status === 429) receipts.delete(key);
        throw error;
      }
      row.failed = false;
      if (options?.retain && !options.retain(row.result)) receipts.delete(key);
      return row.result;
    } },
    deviceInterval: async()=>true,
    devicePost: async step => { calls.push(step); return Response.json(step === 'usercode'
      ? {user_code:'CODE',device_auth_id:'synthetic-challenge',interval:5}
      : step === 'poll' ? {authorization_code:'synthetic-code',code_verifier:'synthetic-verifier'}
      : {access_token:jwt,refresh_token:'synthetic-refresh'}); },
    drainAccount: async () => { calls.push('drain'); return true; },
    status: async () => ({state:'disconnected'}),
    resolveStop: async (o, input) => {
      const {source} = input;
      if (!source || !('room' in source)) throw new Error('expected Matrix source');
      return {owner:o,agent:input.agent,requestId:input.requestId,room_id:source.room,source_event_id:source.event};
    },
    stop: async target => {
      if (!('source_event_id' in target)) throw new Error('expected Matrix target');
      calls.push(`stop:${target.source_event_id}`); return Response.json({ok:true,
      requestId:target.requestId,cancelled:true,interrupted:true},{headers:{[bridgeHeader]:bridgeVersion}}); },
    writeTokenOnce: async () => { calls.push('write'); },
    claimMint: async () => { calls.push('claim'); return true; },
  };
  const routes = createConnectionRoutes(services);
  const req = (body?: unknown, headers: Record<string,string> = {}) => new Request('https://shell.test/api', {
    method:'POST',headers:{origin:'https://shell.test',[bridgeHeader]:bridgeVersion,'idempotency-key':requestId,...headers},
    ...(body === undefined ? {} : {body:typeof body === 'string' ? body : JSON.stringify(body)})});
  return {services,calls,routes,req,setValid:(value:boolean)=>{valid=value;}};
}

for (const operation of ['start','poll','connect','disconnect','stop'] as const) {
  test(`${operation} refuses process bearer before any work`, async () => {
    const f=fixture(); const response=await f.routes[operation](f.req({}, {authorization:'Bearer synthetic'}));
    assert.equal(response.status,401); assert.deepEqual(f.calls,[]);
    assert.equal(response.headers.get('cache-control'),'no-store');
  });
}
test('CSRF and contract mismatch are refused before mutation',async()=>{
  const f=fixture(); assert.equal((await f.routes.start(f.req({}, {origin:'https://foreign.test'}))).status,403);
  assert.equal((await f.routes.start(f.req({}, {[bridgeHeader]:'wrong'}))).status,409); assert.deepEqual(f.calls,[]);
});
test('bounded body rejects oversized stream, malformed JSON and unknown fields',async()=>{
  const f=fixture();
  for(const body of ['x'.repeat(8193),'bad',{owner},[]]) assert.equal((await f.routes.start(f.req(body))).status,400);
  assert.deepEqual(f.calls,[]);
});
test('device start replay and completed poll exchange once, owner-bound sealed ticket',async()=>{
  const f=fixture(); const first=await (await f.routes.start(f.req({}))).json();
  assert.deepEqual(await (await f.routes.start(f.req({}))).json(),first);
  assert.ok(!JSON.stringify(first).includes('synthetic-challenge'));
  const connected=await (await f.routes.poll(f.req({ticket:first.ticket}))).json();
  assert.deepEqual(await (await f.routes.poll(f.req({ticket:first.ticket}))).json(),connected);
  assert.equal(f.calls.filter(c=>c==='exchange').length,1);
  assert.equal(connected.connection_id,agent);
});
test('connect receipt prevents new connection and conflicts on changed tokens',async()=>{
  const f=fixture(); const body={access_token:jwt,refresh_token:'synthetic-refresh'};
  assert.equal((await f.routes.connect(f.req(body))).status,200);
  assert.equal((await f.routes.connect(f.req(body))).status,200);
  assert.equal(f.calls.filter(c=>c==='provider_oauth_connect').length,1);
  assert.equal((await f.routes.connect(f.req({...body,refresh_token:'other'}))).status,409);
});
test('disconnect confirms drain before erasure and replays receipt',async()=>{
  const f=fixture(); await f.routes.disconnect(f.req()); await f.routes.disconnect(f.req());
  assert.deepEqual(f.calls,['drain','provider_oauth_disconnect']);
  const denied=fixture(); denied.services.drainAccount=async()=>false;
  assert.equal((await denied.routes.disconnect(denied.req())).status,503); assert.deepEqual(denied.calls,[]);
});
test('Stop freezes verified source, replays old target after a later turn',async()=>{
  const f=fixture(); const body={agent,requestId,source:{room:'!room:test',event:'$turn'}};
  assert.equal((await f.routes.stop(f.req(body))).status,200);
  f.services.resolveStop=async()=>{throw new Error('must not resolve newer turn');};
  assert.equal((await f.routes.stop(f.req(body))).status,200); assert.deepEqual(f.calls,['stop:$turn']);
});
test('Stop requires acknowledged native interrupt',async()=>{
  const f=fixture();
  f.services.stop=async()=>Response.json({ok:true,requestId,cancelled:true},{headers:{[bridgeHeader]:bridgeVersion}});
  const response=await f.routes.stop(f.req({agent,requestId,source:{room:'!room:test',event:'$turn'}}));
  assert.equal(response.status,503); assert.equal((await response.json()).requestId,requestId);
});
test('mint rejects body and stale generation before provider calls',async()=>{
  const f=fixture(); const mint=createMintRoute(f.services);
  assert.equal((await mint(f.req({owner}))).status,400);
  f.setValid(false); assert.equal((await mint(f.req())).status,403); assert.deepEqual(f.calls,[]);
});
test('mint replay is refused before provider or writer',async()=>{
  const f=fixture(); let claimed=false; f.services.claimMint=async()=>{if(claimed)return false;claimed=true;return true;};
  const mint=createMintRoute(f.services); assert.equal((await mint(f.req())).status,200);
  assert.equal((await mint(f.req())).status,409);
});
test('foreign supervisor owner is refused and no upstream exception escapes',async()=>{
  const f=fixture(); f.services.authenticateSupervisor=async()=>{throw new BoundaryError(403);};
  const response=await createMintRoute(f.services)(f.req()); assert.equal(response.status,403);
  f.services.authenticateSupervisor=async()=>{throw new Error('synthetic-secret-upstream');};
  assert.ok(!(await (await createMintRoute(f.services)(f.req())).text()).includes('synthetic-secret'));
});

test('mint provider response after fencing never reaches writer or caller',async()=>{
  const f=fixture();
  const {sealProviderKey}=await import('./provider-connection-custody.ts');
  f.services.oauth.rpc=async name=>name==='provider_oauth_prepare'?{state:'refresh',
    sealed:sealProviderKey(JSON.stringify({access_token:jwt,refresh_token:'synthetic-refresh',expires_at_ms:4000000000000,lifetime_seconds:3600}),custody,'openai_codex',owner),
    connectionId:agent,revision:1,attempt:requestId,leaseUntil:new Date(Date.now()+300000).toISOString()}:true;
  f.services.oauth.tokenEndpoint=async()=>{f.setValid(false);return Response.json({access_token:jwt,refresh_token:'synthetic-new'});};
  const response=await createMintRoute(f.services)(f.req());
  assert.equal(response.status,403); assert.ok(!f.calls.includes('write'));
  assert.ok(!(await response.text()).includes(jwt));
});
test('mint cached token pulls exact access-only native shape without pushing',async()=>{
  const f=fixture(); const {sealProviderKey}=await import('./provider-connection-custody.ts');
  f.services.oauth.rpc=async()=>({state:'cached',sealed:sealProviderKey(JSON.stringify({access_token:jwt,
    refresh_token:'synthetic-refresh',expires_at_ms:4000000000000,lifetime_seconds:3600}),custody,'openai_codex',owner),
    connectionId:agent,revision:2});
  let written:unknown;
  f.services.writeTokenOnce=async(bound,key,token)=>{assert.deepEqual(bound,authority);assert.equal(key,requestId);written=token;};
  const response=await createMintRoute(f.services)(f.req()); assert.equal(response.status,200);
  const body=await response.json(); assert.equal(written,undefined);
  assert.deepEqual(Object.keys(body).sort(),['access_token','connection_id','expires_at_ms','lifetime_seconds','revision']);
});
test('pending device poll respects provider interval and completed receipt skips throttle',async()=>{
  const f=fixture(); let allowed=true;
  f.services.deviceInterval=async(_owner,_hash,interval)=>{if(interval)return true;const result=allowed;allowed=false;return result;};
  const original=f.services.devicePost;
  f.services.devicePost=async(step,body,signal)=>step==='poll'?new Response(null,{status:403}):original(step,body,signal);
  const routes=createConnectionRoutes(f.services);
  const started=await (await routes.start(f.req({}))).json();
  assert.deepEqual(await (await routes.poll(f.req({ticket:started.ticket}))).json(),{state:'pending'});
  assert.equal((await routes.poll(f.req({ticket:started.ticket}))).status,429);
});
test('registered Next routes import and execute the same handlers',async()=>{
  const f=fixture(); const {registerConnectionServices}=await import('./connection-device-flow.ts');
  registerConnectionServices(f.services);
  const {POST}=await import('../app/api/connections/openai-codex/device/start/route.ts');
  assert.equal((await POST(f.req({}))).status,200);
  const {GET}=await import('../app/api/connections/openai-codex/status/route.ts');
  const response=await GET(new Request('https://shell.test/api',{headers:{origin:'https://shell.test',[bridgeHeader]:bridgeVersion}}));
  assert.equal(response.status,200); assert.deepEqual(await response.json(),{state:'disconnected'});
});

test('Stop retries an unconfirmed interrupt using frozen verified source',async()=>{
  const f=fixture(); let attempts=0;
  f.services.stop=async target=>{
    assert.ok('source_event_id' in target);
    assert.equal(target.source_event_id,'$turn'); assert.deepEqual(Object.keys(target).sort(),['agent','owner','requestId','room_id','source_event_id']);
    if(++attempts===1)return Response.json({state:'unavailable'},{status:503,headers:{[bridgeHeader]:bridgeVersion}});
    return Response.json({ok:true,requestId,cancelled:true,interrupted:true},{headers:{[bridgeHeader]:bridgeVersion}});
  };
  const body={agent,requestId,source:{room:'!room:test',event:'$turn'}};
  assert.equal((await f.routes.stop(f.req(body))).status,503);
  f.services.resolveStop=async()=>{throw new Error('new generation must never be resolved');};
  assert.equal((await f.routes.stop(f.req(body))).status,200); assert.equal(attempts,2);
});
test('device provider rate limit is retryable with the same request key',async()=>{
  const f=fixture(); f.services.devicePost=async()=>new Response(null,{status:429});
  const response=await createConnectionRoutes(f.services).start(f.req({}));
  assert.equal(response.status,429);
  f.services.devicePost=async()=>Response.json({user_code:'CODE',device_auth_id:'synthetic-challenge',interval:5});
  assert.equal((await createConnectionRoutes(f.services).start(f.req({}))).status,200);
});

test('agent-only Stop refuses without guessing a current turn',async()=>{
  const f=fixture();
  f.services.resolveStop=async()=>{throw new Error('source lookup must not run');};
  assert.equal((await f.routes.stop(f.req({agent,requestId}))).status,400);
  assert.deepEqual(f.calls,[]);
});

test('device completion refuses custody replacement until old-login drain is confirmed',async()=>{
  const f=fixture();
  const started=await (await f.routes.start(f.req({}))).json();
  f.services.drainAccount=async()=>false;
  const response=await f.routes.poll(f.req({ticket:started.ticket}));
  assert.equal(response.status,503);
  assert.equal(f.calls.includes('provider_oauth_connect'),false);
});

for (const scenario of ['foreign','non-member','unknown','sender','unavailable','replay'] as const) {
 test(`trusted Stop route ${scenario} validates before effect`,async()=>{
  const f=fixture(); let forwarded:unknown;
  f.services.resolveStop=trustedStopResolver({
   runtime:async()=>({owner:scenario==='foreign'?agent:owner,agent,runtime:'hermes'}),
   identities:async()=>({owner,agent,ownerMatrixUser:'@owner:test',agentMatrixUser:'@agent:test'}),
   roomEvent:async()=>{if(scenario==='unavailable')throw Error('upstream');return scenario==='unknown'?null:
    {event:{room_id:'!room:test',event_id:'$turn',sender:scenario==='sender'?'@other:test':'@owner:test'}};},
   roomState:async()=>({state:scenario==='non-member'?[]:[{type:'m.room.member',state_key:'@agent:test',content:{membership:'join'}}]})
  });
  f.services.stop=async target=>{forwarded=target;f.calls.push('forward');return Response.json({ok:true,requestId,cancelled:true,interrupted:true},{headers:{[bridgeHeader]:bridgeVersion}});};
  const body={agent,requestId,source:{room:'!room:test',event:'$turn'}};
  const response=await f.routes.stop(f.req(body));
  assert.equal(response.status,scenario==='replay'?200:scenario==='unavailable'?503:403);
  if(scenario==='replay'){
   assert.deepEqual(forwarded,{owner,agent,requestId,room_id:'!room:test',source_event_id:'$turn'});
   assert.equal((await f.routes.stop(f.req(body))).status,200);assert.deepEqual(f.calls,['forward']);
  }else assert.deepEqual(f.calls,[]);
 });
}
for (const operation of ['start','poll','connect','disconnect'] as const) {
 test(`${operation} refuses unenrolled owner before claims or provider calls`,async()=>{
  const f=fixture();f.services.authorizeOwner=async()=>false;
  const response=await f.routes[operation](f.req(operation==='poll'?{ticket:'synthetic'}:{}));
  assert.equal(response.status,403);assert.deepEqual(f.calls,[]);
 });
}
test('mint is pull delivery and never invokes the supervisor push writer',async()=>{
 const f=fixture();
 f.services.oauth.rpc=async name=>name==='provider_oauth_prepare'?{state:'cached',sealed:(await import('./provider-connection-custody.ts')).sealProviderKey(JSON.stringify({access_token:jwt,refresh_token:'synthetic',expires_at_ms:4000000000000,lifetime_seconds:3600}),custody,'openai_codex',owner),connectionId:agent,revision:1,expiresAt:new Date(4000000000000).toISOString(),lifetimeSeconds:3600}:true;
 const response=await createMintRoute(f.services)(f.req());
 assert.equal(response.status,200);assert.equal(f.calls.includes('write'),false);
});
test('connect and disconnect resume the same physical drain only after account commit',async()=>{
 for(const operation of ['connect','disconnect'] as const){
  const f=fixture();const calls:string[]=[];let drain:string|undefined;
  f.services.drainAccount=async(_owner,id)=>{drain=id;calls.push('drain');return true;};
  f.services.oauth.rpc=async name=>{calls.push(name);return agent;};
  f.services.resumeAccount=async(_owner,id)=>{assert.equal(id,drain);calls.push('resume');return true;};
  const response=await f.routes[operation](f.req(operation==='connect'?{access_token:jwt,refresh_token:'synthetic',expires_in:3600}:undefined));
  assert.equal(response.status,200);assert.deepEqual(calls,['drain',`provider_oauth_${operation}`,'resume']);
 }
});
for (const operation of ['connect','disconnect'] as const) {
 for (const failure of ['mutation','drain_false','drain_timeout'] as const) {
  test(`${operation} resumes the same durable request after ${failure}`,async()=>{
   const f=fixture();let drain:string|undefined;const events:string[]=[];
   f.services.drainAccount=async(_owner,id)=>{drain=id;events.push('drain');if(failure==='drain_timeout')throw Error('synthetic timeout');return failure!=='drain_false';};
   f.services.oauth.rpc=async()=>{events.push('mutation');throw Error('synthetic mutation failure');};
   f.services.resumeAccount=async(_owner,id)=>{assert.equal(id,drain);events.push('resume');return true;};
   const response=await f.routes[operation](f.req(operation==='connect'?{access_token:jwt,refresh_token:'synthetic',expires_in:3600}:undefined));
   assert.equal(response.status,503);
   assert.deepEqual(events,failure==='mutation'?['drain','mutation','resume']:['drain','resume']);
  });
 }
}

 test('Stop accepts verified owner bearer without cookie authentication',async()=>{
  const f=fixture();
  f.services.authenticateOwnerBearer=async()=>owner;
  f.services.authenticateOwner=async()=>{throw Error('cookie accessed');};
  assert.equal((await f.routes.stop(f.req({agent,requestId,source:{room:'!room:test',event:'$turn'}},{authorization:'Bearer synthetic'}))).status,200);
  assert.deepEqual(f.calls,['stop:$turn']);
 });
 for(const operation of ['start','poll','connect','disconnect','status'] as const){
  test(`${operation} refuses bearer even with owner verifier installed`,async()=>{
   const f=fixture();f.services.authenticateOwnerBearer=async()=>owner;
   assert.equal((await f.routes[operation](f.req({},{authorization:'Bearer synthetic'}))).status,401);
   assert.deepEqual(f.calls,[]);
  });
 }
 for(const scenario of ['invalid','unenrolled','foreign','sender'] as const){
  test(`bearer Stop refuses ${scenario} before host effect`,async()=>{
   const f=fixture();f.services.authenticateOwnerBearer=async()=>{if(scenario==='invalid')throw new BoundaryError(401);return owner;};
   if(scenario==='unenrolled')f.services.authorizeOwner=async()=>false;
   f.services.resolveStop=trustedStopResolver({
    runtime:async()=>({owner:scenario==='foreign'?agent:owner,agent,runtime:'hermes'}),
    identities:async()=>({owner,agent,ownerMatrixUser:'@owner:test',agentMatrixUser:'@agent:test'}),
    roomEvent:async()=>({event:{room_id:'!room:test',event_id:'$turn',sender:scenario==='sender'?'@other:test':'@owner:test'}}),
    roomState:async()=>({state:[{type:'m.room.member',state_key:'@agent:test',content:{membership:'join'}}]})
   });
   assert.equal((await f.routes.stop(f.req({agent,requestId,source:{room:'!room:test',event:'$turn'}},{authorization:'Bearer synthetic'}))).status,scenario==='invalid'?401:403);
   assert.deepEqual(f.calls,[]);
  });
 }

test('G13 publishes native OpenCode alongside disconnected ChatGPT',async()=>{
 const f=fixture();
 f.services.borrowOpenCode=async()=>({api_key:'synthetic-opencode',revision:3});
 const response=await createMintRoute(f.services)(f.req());
 assert.equal(response.status,200);
 assert.deepEqual(await response.json(),{state:'disconnected',opencode_go:{api_key:'synthetic-opencode',revision:3}});
});
test('revocation during a disconnected OAuth read prevents opening OpenCode custody',async()=>{
 const f=fixture();
 f.services.authorizeRuntime=f.services.oauth.authorizeComputer;
 f.services.oauth.rpc=async()=>{f.setValid(false);return {state:'disconnected'};};
 f.services.borrowOpenCode=async()=>{f.calls.push('borrow');return {state:'disconnected'};};
 const response=await createMintRoute(f.services)(f.req());
 assert.equal(response.status,403);
 assert.equal(f.calls.includes('borrow'),false);
});
test('OpenCode publication is fenced again after opening custody',async()=>{
 const f=fixture();
 f.services.borrowOpenCode=async()=>{f.setValid(false);return {api_key:'synthetic-opencode',revision:3};};
 const response=await createMintRoute(f.services)(f.req());
 assert.equal(response.status,403);assert.ok(!(await response.text()).includes('synthetic-opencode'));
});
test('OpenCode transient outage preserves the independent ChatGPT result',async()=>{
 const f=fixture();f.services.borrowOpenCode=async()=>{throw new Error('synthetic-provider-error');};
 const response=await createMintRoute(f.services)(f.req());
 assert.equal(response.status,200);
 assert.deepEqual(await response.json(),{state:'disconnected',opencode_go:{state:'unavailable'}});
});

// ── The OpenCode-only mint (plan 2026-11-21-self-work §12): it never mints a ChatGPT credential ──────────────────
import { createOpenCodeMintRoute } from './connection-mint.ts';
test('opencode mint answers disconnected plus the OpenCode result, and never touches the Codex path',async()=>{
  const f=fixture(); f.services.borrowOpenCode=async o=>{f.calls.push(`borrow:${o}`);return {api_key:'synthetic-opencode-key',revision:3};};
  f.services.oauth.tokenEndpoint=async()=>{throw new Error('the Codex token endpoint must never be called');};
  f.services.oauth.rpc=async name=>{throw new Error(`the Codex store must never be read: ${name}`);};
  const response=await createOpenCodeMintRoute(f.services)(f.req({owner,agent,computer:agent,incarnation:requestId,generation:4}));
  assert.equal(response.status,200);
  const body=await response.json();
  assert.deepEqual(body,{state:'disconnected',opencode_go:{api_key:'synthetic-opencode-key',revision:3}});
  assert.ok(!('access_token' in body) && !('refresh_token' in body) && !('connection_id' in body));
  assert.deepEqual(f.calls,['claim',`borrow:${owner}`]);
});
test('opencode mint without an OpenCode borrower is exactly {state:disconnected}, and an outage is a state, not an error',async()=>{
  const f=fixture(); const mint=createOpenCodeMintRoute(f.services);
  assert.deepEqual(await (await mint(f.req())).json(),{state:'disconnected'});
  const g=fixture(); g.services.borrowOpenCode=async()=>{throw new Error('synthetic-outage');};
  const response=await createOpenCodeMintRoute(g.services)(g.req()); assert.equal(response.status,200);
  assert.deepEqual(await response.json(),{state:'disconnected',opencode_go:{state:'unavailable'}});
});
test('opencode mint keeps the mint admission: body, stale runtime, replay and foreign supervisor',async()=>{
  const f=fixture(); const mint=createOpenCodeMintRoute(f.services);
  assert.equal((await mint(f.req({owner}))).status,400);
  assert.equal((await mint(f.req({owner,agent,computer:agent,incarnation:requestId,generation:5}))).status,403);
  f.setValid(false); assert.equal((await mint(f.req())).status,403);
  const g=fixture(); let claimed=false; g.services.claimMint=async()=>{if(claimed)return false;claimed=true;return true;};
  const again=createOpenCodeMintRoute(g.services); assert.equal((await again(g.req())).status,200); assert.equal((await again(g.req())).status,409);
  const h=fixture(); h.services.authenticateSupervisor=async()=>{throw new BoundaryError(403);};
  assert.equal((await createOpenCodeMintRoute(h.services)(h.req())).status,403);
});

test('owner-turn Stop adds the host terminal state beside the installed clients booleans',async()=>{
  const body={agent,requestId,source:{room:'!room:test',event:'$retried'}};
  for (const [host,expected] of [
    [{interrupted:true,state:'nothing_running'},{status:200,body:{ok:true,requestId,cancelled:true,interrupted:true,state:'nothing_running'}}],
    [{interrupted:true,state:'stopped'},{status:200,body:{ok:true,requestId,cancelled:true,interrupted:true,state:'stopped'}}],
    [{interrupted:false,state:'stop_requested'},{status:200,body:{ok:true,requestId,cancelled:true,interrupted:false,state:'stop_requested'}}],
    // An older host omits the state: derived from the boolean it already sends.
    [{interrupted:true},{status:200,body:{ok:true,requestId,cancelled:true,interrupted:true,state:'stopped'}}],
    [{interrupted:false},{status:200,body:{ok:true,requestId,cancelled:true,interrupted:false,state:'stop_requested'}}],
    // A state contradicting the boolean, or unknown, is an invalid upstream receipt.
    [{interrupted:false,state:'nothing_running'},{status:503}],
    [{interrupted:true,state:'stop_requested'},{status:503}],
    [{interrupted:true,state:'finished'},{status:503}],
  ] as const) {
    const f=fixture(); let calls=0;
    f.services.stop=async()=>{calls++;return Response.json({ok:true,requestId,cancelled:true,...host},{headers:{[bridgeHeader]:bridgeVersion}});};
    const response=await f.routes.stop(f.req(body));
    assert.equal(response.status,expected.status,JSON.stringify(host));
    if('body' in expected){
      assert.deepEqual(await response.json(),expected.body);
      if(!expected.body.interrupted)continue; // unconfirmed stays retryable (next test)
      // Idempotent on requestId: the durable receipt answers a retry without a second host call.
      const again=await f.routes.stop(f.req(body));
      assert.deepEqual(await again.json(),expected.body); assert.equal(calls,1);
      // The same requestId naming another source is refused rather than re-targeted.
      assert.equal((await f.routes.stop(f.req({...body,source:{room:'!room:test',event:'$other'}}))).status,409);
      assert.equal(calls,1);
    }
  }
});

test('owner-turn Stop retries an unconfirmed stop_requested at the host under the same requestId',async()=>{
  const f=fixture(); const replies=[{interrupted:false,state:'stop_requested'},{interrupted:true,state:'stopped'}]; let calls=0;
  f.services.stop=async()=>Response.json({ok:true,requestId,cancelled:true,...replies[Math.min(calls++,1)]},{headers:{[bridgeHeader]:bridgeVersion}});
  const body={agent,requestId,source:{room:'!room:test',event:'$retried'}};
  assert.deepEqual(await (await f.routes.stop(f.req(body))).json(),{ok:true,requestId,cancelled:true,interrupted:false,state:'stop_requested'});
  assert.deepEqual(await (await f.routes.stop(f.req(body))).json(),{ok:true,requestId,cancelled:true,interrupted:true,state:'stopped'});
  assert.equal(calls,2);
  // Once confirmed, the durable receipt answers without another host call.
  assert.deepEqual(await (await f.routes.stop(f.req(body))).json(),{ok:true,requestId,cancelled:true,interrupted:true,state:'stopped'});
  assert.equal(calls,2);
  assert.equal((await f.routes.stop(f.req({...body,source:{room:'!room:test',event:'$other'}}))).status,409);
});
