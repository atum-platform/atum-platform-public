// @vitest-environment node
import {expect,it,vi} from 'vitest';
import {NextRequest} from 'next/server';
import {createHash} from 'node:crypto';
import {companyHostRoute} from './lib/company-host.ts';
import {hostBinding,hostCalls,hostRequest} from '../../../spec/company-host/fixtures.ts';
const state=vi.hoisted(()=>({getUser:vi.fn(async()=>({data:{user:null}}))}));
vi.mock('@supabase/ssr',()=>({createServerClient:()=>({auth:{getUser:state.getUser}})}));
vi.mock('@/lib/supabase/config',()=>({getSupabaseConfig:()=>({url:'http://127.0.0.1:55321',anonKey:'synthetic'})}));
import {bypassesBrowserSession,middleware} from './middleware';

it('company host routes under /api/matrix/ bypass browser sessions without broadening past the prefix',()=>{
  expect(bypassesBrowserSession('/api/matrix/v1/cloud/host/company')).toBe(true);
  expect(bypassesBrowserSession('/api/matrix/v1/cloud/host/company/binding')).toBe(true);
  expect(bypassesBrowserSession('/api/matrix/v1/cloud/host/company/rooms')).toBe(true);
  expect(bypassesBrowserSession('/api/matrix')).toBe(false);
  expect(bypassesBrowserSession('/api/matrixfoo')).toBe(false);
  expect(bypassesBrowserSession('/api/matrix/../dashboard')).toBe(false);
});
it('middleware passes bearer clients to independent host auth, not a login redirect',async()=>{
  const route=companyHostRoute({enrollments:async()=>[{computer:hostBinding.computer,incarnation:hostBinding.incarnation,
    digest:createHash('sha256').update('host-secret').digest('hex'),owners:[hostBinding.owner]}],
    rpc:async name=>name==='company_host_binding'?hostBinding:{native:true},verifyEvidence:async()=>({})});
  for(const [authorization,status] of [['Bearer host-secret',200],['Bearer not-enrolled',403],['',401]] as const) {
    const request=new NextRequest('http://shell.test/api/matrix/v1/cloud/host/company',{method:'POST',headers:{
      authorization,'x-atum-runtime-credential':'runtime-secret','x-atum-computer':hostBinding.computer,
      'x-atum-incarnation':hostBinding.incarnation,'x-atum-host-bridge-contract':'atum.s2.host-bridge/1.0.0',
      'x-atum-company-host':'1','content-type':'application/json'},body:JSON.stringify(hostRequest(hostCalls[0]))});
    const guard=await middleware(request);
    expect(guard.headers.get('x-middleware-next')).toBe('1');
    expect((await route(request)).status).toBe(status);
  }
  expect(state.getUser).not.toHaveBeenCalled();
});
