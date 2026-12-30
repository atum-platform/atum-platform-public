// @vitest-environment node
import {beforeEach, expect, it, vi} from 'vitest';
const f=vi.hoisted(()=>({client:true,config:true,env:{} as Record<string,string>,introspect:vi.fn(),rpc:vi.fn()}));
const matrixEnv={
 ATUM_MATRIX_DOMAIN_ENABLED:'true',
 ATUM_MATRIX_ISSUER:'https://mas.test',
 ATUM_MATRIX_NATIVE_CLIENT_ID:'desktop',
 ATUM_MATRIX_INTROSPECTION_CLIENT_ID:'reader',
 ATUM_MATRIX_INTROSPECTION_CLIENT_SECRET:'fixture',
 ATUM_MATRIX_OPERATOR_CLIENT_ID:'operator',
 ATUM_MATRIX_OPERATOR_CLIENT_SECRET:'fixture',
 ATUM_MATRIX_ADMIN_BASE_URL:'https://admin.test',
};
vi.mock('../supabase/service',()=>({createServiceRoleClient:()=>f.client?{schema:()=>({rpc:f.rpc})}:null}));
vi.mock('../matrix-authority',async importOriginal=>{
 const actual=await importOriginal<typeof import('../matrix-authority')>();
 return {
  ...actual,
  matrixAuthorityConfig:()=>f.config?actual.matrixAuthorityConfig(f.env):null,
  masAuthority:()=>({introspect:f.introspect}),
 };
});
import {ensureOwnerBearer} from '../owner-bearer-startup';
import {ownerAuthentication,ownerBearerRegistered,ownerSession,registerConnectionServices,type ConnectionServices} from '../connection-device-flow';
beforeEach(()=>{
 for(const name of ['atum.shell.connection-services.v1','atum.shell.owner-bearer.v1']) Reflect.deleteProperty(globalThis,Symbol.for(name));
 f.client=true;f.config=true;f.env={...matrixEnv};f.rpc.mockReset();f.introspect.mockResolvedValue({active:false});
 vi.spyOn(console,'info').mockImplementation(()=>{});vi.spyOn(console,'error').mockImplementation(()=>{});
});
const request=()=>new Request('https://shell.test',{headers:{authorization:'Bearer fixture'}});
it('cold route runtime initializes without instrumentation, room verifier or host transport',async()=>{
 expect(ownerBearerRegistered()).toBe(false);
 await ensureOwnerBearer();
 expect(ownerBearerRegistered()).toBe(true);
 await expect(ownerSession(request(),ownerAuthentication(),{ownerBearer:true})).rejects.toMatchObject({status:401});
 expect(f.rpc).not.toHaveBeenCalled();
});
it('partial host composition does not mask a registered owner verifier',async()=>{
 await ensureOwnerBearer();registerConnectionServices({} as ConnectionServices);
 await expect(ownerSession(request(),ownerAuthentication(),{ownerBearer:true})).rejects.toMatchObject({status:401});
});
it.each(['unset','empty'])('resolves a valid MAS identity to the server-owned principal (combined clients %s)',async combined=>{
 if(combined==='empty') {
  f.env.ATUM_MATRIX_IOS_COMBINED_CLIENT_ID='';
  f.env.ATUM_MATRIX_MAC_COMBINED_CLIENT_ID='';
  f.env.ATUM_MATRIX_BROWSER_COMBINED_CLIENT_ID='';
 }
 f.introspect.mockResolvedValue({active:true,client_id:'desktop',token_type:'access_token',scope:'openid',sub:'owner',nbf:0,exp:Math.floor(Date.now()/1000)+60});
 f.rpc.mockResolvedValue({data:{principal:'42000000-0000-4000-8000-000000000001'},error:null});
 await ensureOwnerBearer();
 expect(await ownerSession(request(),ownerAuthentication(),{ownerBearer:true})).toBe('42000000-0000-4000-8000-000000000001');
 expect(f.rpc).toHaveBeenCalledWith('matrix_identity_handle',{p_issuer:matrixEnv.ATUM_MATRIX_ISSUER,p_subject:'owner'});
});
it('admits a configured mac_combined bearer only with urn:atum:account scope',async()=>{
 const macCombined='01M9ASSG4DC6M2K0MTMGDT8JPC';
 f.env.ATUM_MATRIX_MAC_COMBINED_CLIENT_ID=macCombined;
 const now=Math.floor(Date.now()/1000);
 f.introspect.mockResolvedValueOnce({active:true,client_id:macCombined,token_type:'access_token',scope:'openid urn:atum:account urn:matrix:client:api:* urn:matrix:client:device:MACDEVICE123',sub:'owner',nbf:now-10,exp:now+60});
 f.rpc.mockResolvedValue({data:{principal:'42000000-0000-4000-8000-000000000001'},error:null});
 await ensureOwnerBearer();
 expect(await ownerSession(request(),ownerAuthentication(),{ownerBearer:true})).toBe('42000000-0000-4000-8000-000000000001');
 f.introspect.mockResolvedValueOnce({active:true,client_id:macCombined,token_type:'access_token',scope:'openid urn:matrix:client:api:* urn:matrix:client:device:MACDEVICE123',sub:'owner',nbf:now-10,exp:now+60});
 await expect(ownerSession(request(),ownerAuthentication(),{ownerBearer:true})).rejects.toMatchObject({status:401});
});
it.each(['service_role','matrix_config'])('reports only the failed composition stage (%s), then retries',async stage=>{
 f.client=stage!=='service_role';f.config=stage!=='matrix_config';
 await expect(ensureOwnerBearer()).rejects.toMatchObject({status:503});
 expect(console.error).toHaveBeenCalledWith('[atum.owner-bearer]',{registered:false,stage});
 f.client=true;f.config=true;await ensureOwnerBearer();expect(ownerBearerRegistered()).toBe(true);
});
