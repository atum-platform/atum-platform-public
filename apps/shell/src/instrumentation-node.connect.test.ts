import {beforeEach, expect, it, vi} from 'vitest';
const f=vi.hoisted(()=>({room:false,introspect:vi.fn(),rpc:vi.fn(),start:vi.fn(()=>false)}));
vi.mock('./lib/connection-env',()=>({materializeEnvFiles(){}}));
vi.mock('./lib/supabase/service',()=>({createServiceRoleClient:()=>({schema:()=>({rpc:f.rpc})})}));
vi.mock('./lib/connection-startup',()=>({startConnectionServices:f.start}));
vi.mock('./lib/matrix-authority',async importOriginal=>({
 ...await importOriginal<typeof import('./lib/matrix-authority')>(),
 matrixAuthorityConfig:()=>({issuer:'https://mas.test',nativeClientId:'desktop',...(f.room?{roomVerifierAccessToken:'fixture'}:{})}),
 masAuthority:()=>({introspect:f.introspect}),
}));
import {registerNode} from './instrumentation-node';
import {ownerAuthentication,ownerSession} from './lib/connection-device-flow';
beforeEach(()=>{
 Reflect.deleteProperty(globalThis,Symbol.for('atum.shell.owner-bearer.v1'));
 f.introspect.mockReset().mockResolvedValue({active:false});
 f.rpc.mockReset();f.start.mockClear();
});
it.each([false,true])('registers native bearer without room token or host transport (room=%s)',async room=>{
 f.room=room;
 await registerNode();
 const request=new Request('https://shell.test',{headers:{authorization:'Bearer invalid-verification-probe'}});
 await expect(ownerSession(request,ownerAuthentication(),{ownerBearer:true})).rejects.toMatchObject({status:401});
 expect(f.introspect).toHaveBeenCalledWith('invalid-verification-probe');
 expect(f.rpc).not.toHaveBeenCalled();
 expect(f.start).toHaveBeenCalledTimes(room?1:0);
});
