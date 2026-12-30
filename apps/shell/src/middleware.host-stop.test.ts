// @vitest-environment node
import { createServer } from 'node:http';
import { once } from 'node:events';
import { NextRequest } from 'next/server';
import { afterEach, expect, it, vi } from 'vitest';
import { bridgeHeader, bridgeVersion, registerConnectionServices, type ConnectionServices, type StopInput } from './lib/connection-device-flow';
import { hostOwnerBearer } from './lib/host-owner-bearer';
import type { MatrixAuthorityConfig } from './lib/matrix-authority';
import { POST } from './app/api/host/stop/route';
import { POST as agentControlPOST } from './app/api/host/agent-control/route';
import { POST as deskPOST } from './app/api/host/desk/route';

const state = vi.hoisted(() => ({ user: null as {id:string}|null, membership: true, beta: true, getUser: vi.fn(), rpc: vi.fn() }));
vi.mock('@supabase/ssr', () => ({ createServerClient: () => ({
  auth: {getUser: state.getUser.mockImplementation(async () => ({data:{user:state.user}}))},
  schema: () => ({rpc: state.rpc.mockImplementation(async (name:string) => ({data:name==='has_beta_access'?state.beta:state.membership,error:null}))}),
}) }));
vi.mock('@/lib/supabase/config', () => ({getSupabaseConfig: () => ({url:'http://127.0.0.1:55321',anonKey:'synthetic'})}));
import { middleware } from './middleware';
afterEach(() => { vi.unstubAllEnvs(); state.user=null; state.membership=true; state.beta=true; vi.clearAllMocks(); });

for (const path of ['/api/host/stop','/api/host/desk','/api/host/agent-control','/api/connections/openai-codex/mint']) {
  it(`bypasses browser auth only for header-qualified POST ${path}`, async () => {
    for (const authorization of ['Bearer synthetic','Basic invalid','']) {
      const response=await middleware(new NextRequest(`http://shell.test${path}`,{method:'POST',headers:{authorization}}));
      expect(response.headers.get('x-middleware-next')).toBe('1');
      expect(response.headers.get('location')).toBeNull();
    }
    expect(state.getUser).not.toHaveBeenCalled();
    for (const [method,pathname,headers] of [
      ['GET',path,{authorization:'Bearer synthetic'}], ['POST',`${path}/other`,{authorization:'Bearer synthetic'}],
      ['POST',`${path}/`,{authorization:'Bearer synthetic'}], ['POST',path,{}],
    ] as const) {
      expect((await middleware(new NextRequest(`http://shell.test${pathname}`,{method,headers}))).status).toBe(307);
    }
  });
  it(`retains cookie membership and beta gates for ${path}`, async () => {
    state.user={id:'49000000-0000-4000-8000-000000000001'};
    vi.stubEnv('ATUM_ACCOUNT_MEMBERSHIP_ENABLED','true'); vi.stubEnv('ATUM_CLOSED_BETA_ENABLED','true');
    state.membership=false;
    const request=()=>new NextRequest(`http://shell.test${path}`,{method:'POST'});
    expect(await (await middleware(request())).json()).toEqual({error:'membership_inactive'});
    state.membership=true; state.beta=false;
    expect(await (await middleware(request())).json()).toEqual({error:'beta_access_required'});
  });
}

it.each([true, false])('host controls share native admission with combined client enabled=%s', async enabled => {
  const owner='00000000-0000-4000-8000-000000000001', agent='00000000-0000-4000-8000-000000000002';
  const combined = '01MDQW96M08CJ0D1ZS9C69PAMX';
  const stop=vi.fn(async (target:{requestId:string;source?:{kind?:string}})=>Response.json({ok:true,requestId:target.requestId,state:target.source?.kind==='schedule'?'interrupted':'stopped',cancelled:true,interrupted:true},{headers:{[bridgeHeader]:bridgeVersion}}));
  registerConnectionServices({
    oauth:{custody:{sealingKey:Buffer.alloc(32,7),keyVersion:1}}, devicePost:vi.fn(),
    authenticateOwnerBearer:hostOwnerBearer({issuer:'https://mas.test',nativeClientId:'desktop',
      ...(enabled ? {iosCombinedClientId:combined} : {})} as MatrixAuthorityConfig,
      {introspect:async token=>({active:token==='synthetic-owner'||token==='combined',client_id:token==='combined'?combined:'desktop',
        token_type:'access_token',scope:token==='combined'?'openid urn:atum:account urn:matrix:client:api:* urn:matrix:client:device:COMBINEDDEVICE':'openid',
        sub:'owner',exp:Math.floor(Date.now()/1000)+3600,nbf:0})},async()=>({principal:owner})),
    authorizeOwner:async (value:string)=>value===owner,
    resolveDesk:async (value:string,input:{agent:string;read:string},requestId:string)=>({...input,owner:value,requestId,computer:owner,incarnation:agent,generation:0}),
    resolveAgentControl:async (value:string,input:object,requestId:string)=>({...input,owner:value,requestId,computer:owner,incarnation:agent,generation:0}),
    agentControl:async (target:{action:string})=>Response.json({action:target.action,changed:1},{headers:{[bridgeHeader]:bridgeVersion}}),
    admitDesk:async()=>true,
    admitAgentControl:async()=>true,
    desk:async()=>Response.json({read:'memory',enabled:{memory:true,user:true},notes:['[redacted]'],aboutYou:[],modifiedAt:0,truncated:false},{headers:{[bridgeHeader]:bridgeVersion}}),
    receipts:{execute:async (_key:string,_fingerprint:string,work:()=>Promise<unknown>)=>work()},
    resolveStop:async (value:string,{agent,requestId,source}:StopInput)=>{
      if (!source) throw new Error('expected a source');
      if ('kind' in source) return {owner:value,agent,requestId,source};
      return {owner:value,agent,requestId,room_id:source.room,source_event_id:source.event};
    }, stop,
  } as unknown as ConnectionServices);
  const server=createServer(async (incoming,outgoing)=>{
    try {
      const chunks:Buffer[]=[]; for await (const chunk of incoming) chunks.push(Buffer.from(chunk));
      const request=new NextRequest(`http://127.0.0.1${incoming.url}`,{method:incoming.method??'GET',headers:incoming.headers as Record<string,string>,body:Buffer.concat(chunks).toString()});
      const guard=await middleware(request);
      const response=guard.headers.get('x-middleware-next')==='1'?(incoming.url==='/api/host/agent-control'?await agentControlPOST(request):incoming.url==='/api/host/desk'?await deskPOST(request):await POST(request)):guard;
      outgoing.writeHead(response.status,Object.fromEntries(response.headers)); outgoing.end(Buffer.from(await response.arrayBuffer()));
    } catch { outgoing.writeHead(500); outgoing.end(); }
  });
  server.listen(0,'127.0.0.1'); await once(server,'listening');
  try {
    const address=server.address() as {port:number};
    const cases = [
      ['/api/host/stop', {agent,requestId:'00000000-0000-4000-8000-000000000004',source:{room:'!room:test',event:'$source'}},
        {ok:true,cancelled:true}],
      ['/api/host/stop', {agent,requestId:'00000000-0000-4000-8000-000000000003',source:{kind:'schedule',job:'daily',execution:'run-1'}},
        {ok:true,state:'interrupted',cancelled:true}],
      ['/api/host/desk', {agent,read:'memory'}, {read:'memory',notes:['[redacted]']}],
      ['/api/host/agent-control', {agent,action:'pause'}, {action:'pause',changed:1}],
      ['/api/host/agent-control', {agent,action:'resume'}, {action:'resume',changed:1}],
    ] as const;
    for (const [path,input,success] of cases) {
      for (const [token,status,supplemental] of [
        ['synthetic-bad',401,null], ['synthetic-owner',200,null],
        ['combined',enabled ? 200 : 401,null], ['combined',401,'Bearer another-device'],
      ] as const) {
        const response=await fetch(`http://127.0.0.1:${address.port}${path}`,{method:'POST',redirect:'manual',credentials:'omit',
          headers:{authorization:`Bearer ${token}`,[bridgeHeader]:bridgeVersion,
            ...(supplemental ? {'x-atum-matrix-authorization':supplemental} : {})},body:JSON.stringify(input)});
        expect(response.status).toBe(status);
        expect(response.headers.get('location')).toBeNull();
        const body=await response.json();
        if (status===200) expect(body).toMatchObject(success);
      }
    }
    expect(stop).toHaveBeenCalledTimes(enabled ? 4 : 2);
    expect(state.getUser).not.toHaveBeenCalled();
  } finally { await new Promise<void>((resolve,reject)=>server.close(error=>error?reject(error):resolve())); }
});

for (const method of ['GET','POST','DELETE']) it(`training confirmation bearer ${method} uses exact route admission`,async()=>{
  const path='/api/connections/openai-codex/training-confirmation';
  expect((await middleware(new NextRequest(`http://shell.test${path}`,{method,headers:{authorization:'Bearer synthetic'}}))).headers.get('x-middleware-next')).toBe('1');
  for(const suffix of ['', '/', '/other']) {
    const headers=suffix?{authorization:'Bearer synthetic'}:{};
    expect((await middleware(new NextRequest(`http://shell.test${path}${suffix}`,{method,headers}))).status).toBe(307);
  }
  expect((await middleware(new NextRequest(`http://shell.test${path}`,{method:'PUT',headers:{authorization:'Bearer synthetic'}}))).status).toBe(307);
});

it('training confirmation cookie calls retain membership and beta gates',async()=>{
  state.user={id:'49000000-0000-4000-8000-000000000001'};
  vi.stubEnv('ATUM_ACCOUNT_MEMBERSHIP_ENABLED','true'); vi.stubEnv('ATUM_CLOSED_BETA_ENABLED','true');
  for(const method of ['GET','POST','DELETE']) {
    const request=()=>new NextRequest('http://shell.test/api/connections/openai-codex/training-confirmation',{method});
    state.membership=false;
    expect(await (await middleware(request())).json()).toEqual({error:'membership_inactive'});
    state.membership=true; state.beta=false;
    expect(await (await middleware(request())).json()).toEqual({error:'beta_access_required'});
    state.beta=true;
  }
});

it('Connect issuer admits only bearer POST to route auth; JWKS is public and cookie gates remain',async()=>{
 for(const [path,method,headers] of [
  ['/api/work/connect/assertion','POST',{authorization:'Bearer invalid'}],
  ['/api/work/connect/jwks','GET',{}],
 ] as const) expect((await middleware(new NextRequest(`http://shell.test${path}`,{method,headers}))).headers.get('x-middleware-next')).toBe('1');
 expect((await middleware(new NextRequest('http://shell.test/api/work/connect/assertion',{method:'POST'}))).status).toBe(307);
});
