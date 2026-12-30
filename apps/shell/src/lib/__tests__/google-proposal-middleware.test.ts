// @vitest-environment node
import { NextRequest } from 'next/server';
import { afterEach, expect, it, vi } from 'vitest';
const state = vi.hoisted(()=>({user:null as {id:string}|null, membership:true, getUser:vi.fn()}));
vi.mock('@supabase/ssr',()=>({createServerClient:()=>({
 auth:{getUser:state.getUser.mockImplementation(async()=>({data:{user:state.user}}))},
 schema:()=>({rpc:async()=>({data:state.membership,error:null})}),
})}));
vi.mock('@/lib/supabase/config',()=>({getSupabaseConfig:()=>({url:'https://unused.invalid',anonKey:'synthetic'})}));
import { middleware } from '../../middleware';
afterEach(()=>{vi.unstubAllEnvs();vi.clearAllMocks();state.user=null;state.membership=true;});
const path='/api/connections/google/proposals', id='11111111-1111-4111-8111-111111111111';
it.each(['GET','delivered','approve','decline'])('admits native bearer to Google card %s verifier',async action=>{
 const response=await middleware(new NextRequest(`https://shell.test${path}${action==='GET'?'':`/${id}/${action}`}`,{
  method:action==='GET'?'GET':'POST',headers:{authorization:'Bearer synthetic'}}));
 expect(response.headers.get('x-middleware-next')).toBe('1');expect(state.getUser).not.toHaveBeenCalled();
});
it('retains browser authentication for cookie proposal callers',async()=>{
 const response=await middleware(new NextRequest(`https://shell.test${path}`));
 expect(response.status).toBe(307);expect(state.getUser).toHaveBeenCalledOnce();
});
it('retains browser membership gates on card decisions',async()=>{
 state.user={id:'owner'};state.membership=false;vi.stubEnv('ATUM_ACCOUNT_MEMBERSHIP_ENABLED','true');
 const response=await middleware(new NextRequest(`https://shell.test${path}/${id}/approve`,{method:'POST'}));
 expect(response.status).toBe(403);expect(await response.json()).toEqual({error:'membership_inactive'});
});
