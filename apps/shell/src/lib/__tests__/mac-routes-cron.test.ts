// @vitest-environment node
import { afterEach, expect, it, vi } from 'vitest';
vi.mock('server-only',()=>({}));
const configured=vi.hoisted(()=>vi.fn(()=>true));
const sweep=vi.hoisted(()=>vi.fn(async()=>({dryRun:false,actions:[]})));
vi.mock('@/lib/mac-cloudflare-runtime',()=>({nativeMacRuntime:()=>({sweep}),nativeMacConfigured:configured}));
vi.mock('@/lib/supabase/service',()=>({createServiceRoleClient:()=>({})}));
import { GET, POST } from '../../app/api/cron/mac-routes/route';
afterEach(()=>{vi.unstubAllEnvs();vi.clearAllMocks();});
it('GET authenticates before applying the scheduled sweep',async()=>{
 vi.stubEnv('CRON_SECRET','fake-cron-secret');
 expect((await GET(new Request('https://test/api/cron/mac-routes'))).status).toBe(401);
 expect(sweep).not.toHaveBeenCalled();
 expect((await GET(new Request('https://test/api/cron/mac-routes',{headers:{authorization:'Bearer fake-cron-secret'}}))).status).toBe(200);
 expect(sweep).toHaveBeenCalledWith(true);
});
it('POST preserves explicit dry-run inspection',async()=>{
 vi.stubEnv('CRON_SECRET','fake-cron-secret');
 await POST(new Request('https://test/api/cron/mac-routes',{method:'POST',headers:{authorization:'Bearer fake-cron-secret'}}));
 expect(sweep).toHaveBeenCalledWith(false);
});

it('authorized cron returns 200 disabled before creating a service client',async()=>{
 vi.stubEnv('CRON_SECRET','fake-cron-secret');configured.mockReturnValueOnce(false);
 const response=await GET(new Request('https://test/api/cron/mac-routes',{headers:{authorization:'Bearer fake-cron-secret'}}));
 expect(response.status).toBe(200);expect(await response.json()).toEqual({disabled:true});expect(sweep).not.toHaveBeenCalled();
});
