import {readFileSync} from 'node:fs';
import {createHash} from 'node:crypto';
import {describe,it,expect,vi} from 'vitest';
import {videoGenerationConsentRoutes,VIDEO_WORDING,VIDEO_WORDING_SHA256} from '../../../../../lib/video-generation-consent';
import {GET,POST,DELETE} from './route';
import {BoundaryError,registerConnectionServices,bridgeHeader,bridgeVersion,type ConnectionServices} from '../../../../../lib/connection-device-flow';
const owner='11111111-1111-4111-8111-111111111111';
const key='22222222-2222-4222-8222-222222222222';
const empty={current:false,wordingVersion:null,provider:'minimax',providerModel:'minimax/hailuo-3-max',locale:'en',confirmedAt:null,revision:null};
function fixture() {
  const rpc=vi.fn(async(_name:string,args:Record<string,unknown>):Promise<unknown>=>args.p_action==='confirm'
    ? {...empty,current:true,wordingVersion:'minimax-video-v1',confirmedAt:'2026-11-17T00:00:00Z',revision:1} : empty);
  const services={authenticateOwner:vi.fn(async()=>owner),authenticateOwnerBearer:vi.fn(async()=>owner),authorizeOwner:vi.fn(async()=>true)} as unknown as ConnectionServices;
  return {rpc,services,handle:videoGenerationConsentRoutes(services,rpc)};
}
function request(method='GET',body?:unknown,headers:Record<string,string>={}) {
  return new Request('https://shell.test/api/media/video-generation/consent',{method,headers:{[bridgeHeader]:bridgeVersion,...headers},
    ...(body===undefined?{}:{body:JSON.stringify(body)})});
}
describe('video consent boundary',()=>{
  it('wires normal route entry points',async()=>{
    const f=fixture(); f.services.videoGenerationConsent=f.handle; registerConnectionServices(f.services);
    expect((await GET(request())).status).toBe(200);
    expect((await POST(request('POST',{wordingVersion:'minimax-video-v1'}))).status).toBe(200);
    f.rpc.mockResolvedValue({current:false,revision:2});
    expect((await DELETE(request('DELETE',undefined,{'idempotency-key':key}))).status).toBe(200);
  });
  it('pins every UTF-8 wording hash',()=>{
    for(const locale of ['en','vi'] as const) for(const kind of ['checkbox','disclosure'] as const)
      expect(createHash('sha256').update(VIDEO_WORDING[locale][kind]).digest('hex')).toBe(VIDEO_WORDING_SHA256[locale][kind]);
  });
  it('pins SQL and documentation to the same wording bytes',()=>{
    const sql=readFileSync('../../supabase/migrations/0508_video_generation_consent.sql','utf8');
    const contract=readFileSync('../../docs/operations/video-generation-consent.md','utf8');
    for(const locale of ['en','vi'] as const) for(const kind of ['checkbox','disclosure'] as const) {
      expect(sql).toContain(VIDEO_WORDING_SHA256[locale][kind]);
      expect(contract).toContain(VIDEO_WORDING_SHA256[locale][kind]);
      expect(contract).toContain(VIDEO_WORDING[locale][kind]);
    }
  });
  it('returns empty authority and no-store',async()=>{
    const f=fixture(); const response=await f.handle(request());
    expect(await response.json()).toEqual(empty); expect(response.headers.get('cache-control')).toBe('no-store');
    expect(f.rpc).toHaveBeenCalledWith('video_generation_consent',{p_owner:owner,p_action:'read',p_input:{}});
  });
  it('keeps loading pending and errors unavailable',async()=>{
    const f=fixture(); let resolve!:(value:unknown)=>void;
    f.rpc.mockImplementation(()=>new Promise(r=>{resolve=r;}));
    let settled=false; const pending=f.handle(request()).then(r=>{settled=true;return r;});
    await new Promise(r=>setTimeout(r,0)); expect(settled).toBe(false);
    resolve(empty); expect((await pending).status).toBe(200);
    f.rpc.mockRejectedValue(new Error('authority')); const error=await f.handle(request());
    expect(error.status).toBe(503); expect(await error.json()).toEqual({state:'unavailable'});
  });
  it('refuses partial or malformed authority',async()=>{
    const f=fixture(); for(const result of [null,{}, {current:false}, {...empty,provider:null}, {...empty,current:true}]) {
      f.rpc.mockResolvedValue(result); expect((await f.handle(request())).status).toBe(503);
    }
  });
  it('accepts exact wording and refuses client-owned authority',async()=>{
    const f=fixture(); const body={wordingVersion:'minimax-video-v1'};
    expect((await f.handle(request('POST',body))).status).toBe(200);
    for(const extra of [{owner},{locale:'vi'},{revision:2},{confirmedAt:'now'}]) expect((await f.handle(request('POST',{...body,...extra}))).status).toBe(400);
    expect((await f.handle(request('POST',{wordingVersion:'old'}))).status).toBe(409);
    expect((await f.handle(request('GET',undefined,{[bridgeHeader]:'old'}))).status).toBe(409);
  });
  it('uses cookie/CSRF and bearer auth parity, and owner mutation authorization',async()=>{
    const f=fixture(); await f.handle(request()); expect(f.services.authenticateOwner).toHaveBeenCalledOnce();
    for(const method of ['GET','POST','DELETE']) {
      f.rpc.mockResolvedValue(method==='DELETE'?{current:false,revision:2}:method==='POST'
        ? {...empty,current:true,wordingVersion:'minimax-video-v1',confirmedAt:'2026-11-17T00:00:00Z',revision:1}:empty);
      expect((await f.handle(request(method,method==='POST'?{wordingVersion:'minimax-video-v1'}:undefined,
        {authorization:'Bearer fake','idempotency-key':key}))).status).toBe(200);
    }
    expect(f.services.authenticateOwnerBearer).toHaveBeenCalledTimes(3);
    vi.mocked(f.services.authorizeOwner).mockResolvedValue(false);
    expect((await f.handle(request('POST',{wordingVersion:'minimax-video-v1'}))).status).toBe(403);
    vi.mocked(f.services.authenticateOwner!).mockRejectedValue(new BoundaryError(403));
    expect((await f.handle(request('POST',{wordingVersion:'minimax-video-v1'}))).status).toBe(403);
    vi.mocked(f.services.authenticateOwnerBearer!).mockRejectedValue(new BoundaryError(401));
    expect((await f.handle(request('GET',undefined,{authorization:'Bearer invalid'}))).status).toBe(401);
  });
  it('replays DELETE with the same receipt key',async()=>{
    const f=fixture(); f.rpc.mockResolvedValue({current:false,revision:2});
    for(let i=0;i<2;i++) expect(await (await f.handle(request('DELETE',undefined,{'idempotency-key':key}))).json()).toEqual({current:false,revision:2});
    expect(f.rpc.mock.calls).toEqual(Array(2).fill(['video_generation_consent',{p_owner:owner,p_action:'revoke',p_input:{requestId:key}}]));
    expect((await f.handle(request('DELETE'))).status).toBe(400);
  });
});
