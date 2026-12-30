// @vitest-environment node
import {expect,it,vi} from 'vitest';

it('preserves 401 errors from an instrumentation module instance in a fresh route instance',async()=>{
 const startup=await import('../connection-device-flow');
 const error=new startup.BoundaryError(401);
 vi.resetModules();
 const route=await import('../connection-device-flow');
 expect(error).toBeInstanceOf(route.BoundaryError);
 const response=route.failure(error);
 expect(response.status).toBe(401);
 expect(await response.json()).toEqual({state:'refused'});
 expect(route.failure(new Error('private')).status).toBe(503);
});
