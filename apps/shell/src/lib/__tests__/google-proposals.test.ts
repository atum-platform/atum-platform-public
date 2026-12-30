// @vitest-environment node
import { afterEach, expect, it, vi } from 'vitest';
import { googleProposalRoute } from '../google-proposals';
import { bridgeHeader, bridgeVersion, BoundaryError, type ConnectionServices } from '../connection-device-flow';
import type { Rpc } from '../matrix-authority';
const id='11111111-1111-4111-8111-111111111111', digest='a'.repeat(64);
function fixture() {
 vi.stubEnv('ATUM_GOOGLE_MCP_ENABLED','true');
 const services={authenticateOwner:vi.fn(async()=> 'owner'),authenticateOwnerBearer:vi.fn(async(request:Request)=>{
  if(request.headers.get('authorization')!=='Bearer owner')throw new BoundaryError(401);
  return 'owner';
 }),authorizeOwner:vi.fn(async()=>true)} as unknown as ConnectionServices;
 const cards=[{proposalId:id,operationId:id,agent:'agent',room:'!room:test',draft:{body:'exact'},digest,status:'awaiting_owner'}];
 const rpc=vi.fn(async(name:string)=>name==='google_mcp_owner_cards'?cards:true) as Rpc;
 const boundary=vi.fn(async()=>30);
 const ownerToken=vi.fn(), ownerCheck=vi.fn();
 return {services,rpc,boundary,cards,ownerToken,handle:googleProposalRoute({services,rpc,boundary,ownerToken,ownerCheck})};
}
function request(action?:string,body:unknown={digest},token?:string) {
 return new Request('https://shell.test/api/connections/google/proposals'+(action?`/${id}/${action}`:''),{
  method:action?'POST':'GET',headers:{[bridgeHeader]:bridgeVersion,...(token?{authorization:`Bearer ${token}`}:{})},
  ...(action?{body:JSON.stringify(body)}:{})});
}
afterEach(()=>vi.unstubAllEnvs());
it('lists exact canonical drafts and digest for cookie owner',async()=>{
 const f=fixture();const r=await f.handle(request());expect(r.status).toBe(200);expect(await r.json()).toEqual({proposals:f.cards});
 expect(f.rpc).toHaveBeenCalledWith('google_mcp_owner_cards',{p_owner:'owner'});
});
it.each(['delivered','approve','decline'])('accepts human bearer %s once through SQL',async action=>{
 const f=fixture();const r=await f.handle(request(action,{digest},'owner'),id,action);
 expect(r.status).toBe(200);expect(await r.json()).toMatchObject({proposalId:id,digest,status:action==='delivered'?'delivered':action==='approve'?'confirmed':'declined'});
 expect(f.rpc).toHaveBeenCalledWith('google_mcp_owner_decide',{p_owner:'owner',p_operation:id,p_digest:digest,p_action:action,p_boundary:action==='delivered'?30:null});
 expect(f.boundary).toHaveBeenCalledTimes(action==='delivered'?1:0);
});
it.each(['agent','invalid'])('refuses %s bearer before proposal lookup',async token=>{
 const f=fixture();expect((await f.handle(request('approve',{digest},token),id,'approve')).status).toBe(401);
 expect(f.rpc).not.toHaveBeenCalled();
});
it('refuses a denied cookie owner',async()=>{
 const f=fixture();vi.mocked(f.services.authorizeOwner).mockResolvedValue(false);
 expect((await f.handle(request())).status).toBe(403);expect(f.rpc).not.toHaveBeenCalled();
});
it.each(['digest mismatch','superseded','expired','replayed','foreign owner'])('returns 409 for %s',async mode=>{
 const f=fixture();if(mode==='superseded'||mode==='expired'||mode==='foreign owner')f.cards.length=0;
 if(mode==='replayed')vi.mocked(f.rpc).mockImplementation(async name=>name==='google_mcp_owner_cards'?f.cards:false);
 const r=await f.handle(request('approve',{digest:mode==='digest mismatch'?'b'.repeat(64):digest}),id,'approve');
 expect(r.status).toBe(409);
});
it.each([{digest,room:'!forged'}, {digest,owner:'other'}, {}, {digest:'bad'}])('refuses model-selected fields or malformed input %j',async body=>{
 const f=fixture();expect((await f.handle(request('approve',body),id,'approve')).status).toBe(400);
 expect(f.rpc).not.toHaveBeenCalledWith('google_mcp_owner_decide',expect.anything());
});
it('keeps delivery unavailable when verified Synapse ordering is unavailable',async()=>{
 const f=fixture();f.boundary.mockRejectedValue(Error('offline'));
 expect((await f.handle(request('delivered'),id,'delivered')).status).toBe(503);
 expect(f.rpc).not.toHaveBeenCalledWith('google_mcp_owner_decide',expect.anything());
});

it.each(['runtime','desktop'])('uses real native owner admission to refuse a %s Matrix API token',async clientId=>{
 const {hostOwnerBearer}=await import('../host-owner-bearer');
 const f=fixture();const identities=vi.fn(async()=>{throw Error('must not reach identity RPC');});
 f.services.authenticateOwnerBearer=hostOwnerBearer({issuer:'https://mas.test',nativeClientId:'desktop'} as any,
  {introspect:async()=>({active:true,client_id:clientId,token_type:'access_token',sub:'OWNER',
   scope:'urn:matrix:client:api:* urn:matrix:client:device:DEVICE',exp:Date.now()/1000+3600,nbf:0,iss:'https://mas.test'})},identities);
 expect((await f.handle(request('approve',{digest},'agent'),id,'approve')).status).toBe(401);
 expect(identities).not.toHaveBeenCalled();expect(f.rpc).not.toHaveBeenCalled();
});
