// @vitest-environment node
import {afterEach, beforeEach, expect, it, vi} from 'vitest';
import {generateKeyPairSync,createHash,createPublicKey,verify} from 'node:crypto';
import {BoundaryError,registerConnectionServices,type ConnectionServices} from '@/lib/connection-device-flow';
import {POST} from './route';
import {GET} from '../jwks/route';
const cookie = vi.hoisted(()=>({user:null as {id:string}|null,sameOrigin:true}));
vi.mock('@/lib/supabase/server',()=>({createClient:async()=>({auth:{getUser:async()=>({data:{user:cookie.user},error:null})}})}));
vi.mock('@/lib/security/csrf',()=>({hasSameOrigin:()=>cookie.sameOrigin}));
const owner='42000000-0000-4000-8000-000000000001';
const authenticateOwner=vi.fn();
const authenticateOwnerBearer=vi.fn();
beforeEach(()=>{
 const pair=generateKeyPairSync('ed25519');
 vi.stubEnv('ATUM_CONNECT_ASSERTION_PRIVATE_KEY',pair.privateKey.export({format:'jwk'}).d!);
 vi.stubEnv('ATUM_CONNECT_ASSERTION_KEY_ID',createHash('sha256').update(pair.publicKey.export({format:'der',type:'spki'})).digest('base64url'));
 vi.stubEnv('ATUM_CONNECT_ASSERTION_ISSUER','https://api.atumplatform.com');
 vi.stubEnv('ATUM_CONNECT_ASSERTION_AUDIENCE','https://relay.atumplatform.com');
 authenticateOwner.mockResolvedValue(owner);authenticateOwnerBearer.mockResolvedValue(owner);
 registerConnectionServices({authenticateOwner,authenticateOwnerBearer} as unknown as ConnectionServices);
});
afterEach(()=>{vi.unstubAllEnvs();vi.restoreAllMocks();});
const request=(bearer=false)=>new Request('https://api.atumplatform.com/api/work/connect/assertion',{method:'POST',headers:bearer?{authorization:'Bearer fixture'}:{},body:JSON.stringify({sub:'forged',aud:'https://evil.test',exp:9999999999})});
it('mints verifiable bytes for the session owner, fixed audience and 60-second expiry',async()=>{
 const before=Math.floor(Date.now()/1000);const response=await POST(request());
 expect(response.status).toBe(200);expect(response.headers.get('cache-control')).toBe('no-store');
 const {assertion}=await response.json();const [header,payload,signature]=assertion.split('.');
 const claims=JSON.parse(Buffer.from(payload,'base64url').toString());
 expect(claims).toMatchObject({sub:owner,iss:'https://api.atumplatform.com',aud:'https://relay.atumplatform.com',exp:claims.iat+60});
 expect(claims.iat).toBeGreaterThanOrEqual(before);
 expect(JSON.parse(Buffer.from(header,'base64url').toString()).typ).toBe('atum-relay-assertion+jwt');
 const jwks=await (await GET()).json();expect(jwks.keys[0].d).toBeUndefined();
 expect(verify(null,Buffer.from(`${header}.${payload}`),createPublicKey({key:jwks.keys[0],format:'jwk'}),Buffer.from(signature,'base64url'))).toBe(true);
});
it('refuses missing or invalid sessions before signing',async()=>{
 authenticateOwner.mockRejectedValue(new BoundaryError(401));
 expect((await POST(request())).status).toBe(401);
 authenticateOwnerBearer.mockRejectedValue(new BoundaryError(401));
 expect((await POST(request(true))).status).toBe(401);
});
it('uses the verified native bearer principal',async()=>{
 expect((await POST(request(true))).status).toBe(200);expect(authenticateOwnerBearer).toHaveBeenCalled();
});
it('fails closed without a valid purpose-specific key',async()=>{
 vi.stubEnv('ATUM_CONNECT_ASSERTION_PRIVATE_KEY','');expect((await POST(request())).status).toBe(503);
});
it('issues unique assertions on repeated requests',async()=>{
 expect((await (await POST(request())).json()).assertion).not.toBe((await (await POST(request())).json()).assertion);
});

it('uses the actual cookie session guard and rejects missing session or cross-origin POST',async()=>{
 registerConnectionServices({} as ConnectionServices);
 cookie.user=null;
 expect((await POST(request())).status).toBe(401);
 cookie.user={id:owner};cookie.sameOrigin=false;
 expect((await POST(request())).status).toBe(403);
 cookie.sameOrigin=true;
 expect((await POST(request())).status).toBe(200);
});
