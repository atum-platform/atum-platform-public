import {describe,it,expect,vi} from 'vitest';
import {GET,POST,DELETE} from './route';
import {bridgeHeader,bridgeVersion,BoundaryError,registerConnectionServices,type ConnectionServices} from '../../../../../lib/connection-device-flow';
import {trainingConfirmationRoutes} from '../../../../../lib/training-confirmation';
const owner='11111111-1111-4111-8111-111111111111';
const key='22222222-2222-4222-8222-222222222222';
function fixture() {
  const rpc=vi.fn(async (_name:string,input:Record<string,unknown>):Promise<Record<string,unknown>>=> {
    if (input.p_action==='revoke') return {completed:false};
    if (input.p_action==='finish') return {current:false,revision:2,completed:true};
    return {current:true,wordingVersion:'chatgpt-google-v1',connectionId:key,confirmedAt:'2026-11-16T00:00:00Z',revision:1};
  });
  const services={authenticateOwner:vi.fn(async()=>owner),authenticateOwnerBearer:vi.fn(async()=>owner),authorizeOwner:vi.fn(async()=>true),
    drainAccount:vi.fn(async()=>true),resumeAccount:vi.fn(async()=>true)} as unknown as ConnectionServices;
  services.trainingConfirmation=trainingConfirmationRoutes(services,rpc);
  registerConnectionServices(services);
  return {rpc,services};
}
function request(method:string,body?:unknown,headers:Record<string,string>={}) {
  return new Request('https://shell.test/api/connections/openai-codex/training-confirmation',{
    method,headers:{[bridgeHeader]:bridgeVersion,...headers},...(body===undefined?{}:{body:JSON.stringify(body)})});
}
const input={wordingVersion:'chatgpt-google-v1',connectionId:key,transferWordingVersion:'chatgpt-google-transfer-v1'};
describe('training confirmation owner routes',()=>{
  it('gets the session-owned projection',async()=>{
    const f=fixture(); expect((await GET(request('GET'))).status).toBe(200);
    expect(f.rpc).toHaveBeenCalledWith('provider_training_confirmation',{p_owner:owner,p_action:'read',p_input:{}});
  });
  it('accepts only explicit wording and connection fields',async()=>{
    const f=fixture(); expect((await POST(request('POST',input))).status).toBe(200);
    for(const extra of [{owner:key},{confirmedAt:'now'},{tokens:'secret'},{locale:'en'}])
      expect((await POST(request('POST',{...input,...extra}))).status).toBe(400);
    expect(f.rpc).toHaveBeenCalledTimes(1);
  });
  it('rejects the former wording id with 409 before RPC',async()=>{
    const f=fixture();
    expect((await POST(request('POST',{...input,wordingVersion:'chatgpt-training-off-v1'}))).status).toBe(409);
    expect(f.rpc).not.toHaveBeenCalled();
  });
  it('maps stale wording or connection to 409',async()=>{
    const f=fixture(); f.rpc.mockRejectedValue(new Error('connection_authority_unavailable',{cause:{code:'PT409'}}));
    expect((await POST(request('POST',input))).status).toBe(409);
  });
  it('fences then finishes without stopping or resuming the account',async()=>{
    const f=fixture(); const events:string[]=[];
    f.rpc.mockImplementation(async(_name,input)=>{events.push(String(input.p_action));return {completed:input.p_action==='finish',revision:2};});
    vi.mocked(f.services.drainAccount).mockImplementation(async()=>{events.push('drain');return true;});
    vi.mocked(f.services.resumeAccount).mockImplementation(async()=>{events.push('resume');return true;});
    const response=await DELETE(request('DELETE',undefined,{'idempotency-key':key}));
    expect(await response.json()).toEqual({current:false,revision:2});
    expect(events).toEqual(['revoke','finish']);
  });
  it('retries finish with the same key after a live lease releases',async()=>{
    const f=fixture(); expect((await DELETE(request('DELETE'))).status).toBe(400);
    f.rpc.mockImplementationOnce(async()=>({completed:false}));
    f.rpc.mockRejectedValueOnce(new Error('connection_authority_unavailable',{cause:{message:'training_drain_pending'}}));
    const attempt=()=>DELETE(request('DELETE',undefined,{'idempotency-key':key}));
    expect((await attempt()).status).toBe(503);
    expect((await attempt()).status).toBe(200);
    expect(f.services.drainAccount).not.toHaveBeenCalled();
    expect(f.services.resumeAccount).not.toHaveBeenCalled();
    expect(f.rpc.mock.calls.map(([,i])=>i.p_action)).toEqual(['revoke','finish','revoke','finish']);
  });
  it('allows a replacement key to wait for drain and then complete',async()=>{
    const f=fixture(); let live=true;
    const replacement='33333333-3333-4333-8333-333333333333';
    f.rpc.mockImplementation(async(_name,input)=> {
      if (input.p_action==='confirm') return {current:true,revision:3};
      return {completed:!live,revision:2};
    });
    const attempt=(id:string)=>DELETE(request('DELETE',undefined,{'idempotency-key':id}));
    expect((await attempt(key)).status).toBe(503);
    expect((await attempt(replacement)).status).toBe(503);
    live=false;
    expect(await (await attempt(replacement)).json()).toEqual({current:false,revision:2});
    expect((await POST(request('POST',input))).status).toBe(200);
  });
  it('uses the desktop bearer verifier for all three methods',async()=>{
    const f=fixture();
    for(const method of ['GET','POST','DELETE']) {
      expect((await f.services.trainingConfirmation!(request(method,method==='POST'?input:undefined,
        {authorization:'Bearer synthetic','idempotency-key':key}))).status).toBe(200);
    }
    expect(f.services.authenticateOwnerBearer).toHaveBeenCalledTimes(3);
    expect(f.services.authenticateOwner).not.toHaveBeenCalled();
    vi.mocked(f.services.authenticateOwnerBearer!).mockRejectedValue(new BoundaryError(401));
    expect((await GET(request('GET',undefined,{authorization:'Bearer invalid'}))).status).toBe(401);
  });
  it('replays a completed DELETE without another drain',async()=>{
    const f=fixture(); f.rpc.mockResolvedValue({completed:true,revision:2} as never);
    expect((await DELETE(request('DELETE',undefined,{'idempotency-key':key}))).status).toBe(200);
    expect(f.services.drainAccount).not.toHaveBeenCalled();
  });
  it('refuses unauthenticated, forbidden and contract-mismatched requests',async()=>{
    const f=fixture();
    expect((await GET(request('GET',undefined,{[bridgeHeader]:'old'}))).status).toBe(409);
    vi.mocked(f.services.authorizeOwner).mockResolvedValue(false);
    expect((await POST(request('POST',input))).status).toBe(403);
    vi.mocked(f.services.authenticateOwner!).mockRejectedValue(new BoundaryError(401));
    expect((await GET(request('GET'))).status).toBe(401);
    expect(f.rpc).not.toHaveBeenCalled();
  });
});
