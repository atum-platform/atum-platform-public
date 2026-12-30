// @vitest-environment node
import { expect,it,vi } from 'vitest';
const state=vi.hoisted(()=>({handle:vi.fn()}));
vi.mock('@/lib/matrix-domain-server',()=>({handleMatrixDomain:state.handle}));
import { matrixV1RouteHandler } from '@/lib/matrix-v1-test-helper';
const catalog = matrixV1RouteHandler('companies/[companyId]/store/catalog', 'GET');
const purchase = matrixV1RouteHandler('companies/[companyId]/store/purchases', 'POST');
const recover = matrixV1RouteHandler('companies/[companyId]/store/purchases/[purchaseId]', 'GET');
const receipts = matrixV1RouteHandler('companies/[companyId]/store/receipts', 'GET');
const inventory = matrixV1RouteHandler('companies/[companyId]/store/entitlements', 'GET');
const cancel = matrixV1RouteHandler('companies/[companyId]/store/entitlements/[entitlementId]/cancel', 'POST');
const agents = matrixV1RouteHandler('companies/[companyId]/agents', 'GET');
it('delegates authentication and negotiation to the domain; path is the sole payer selector',async()=>{
 const companyId='42000000-0000-4000-8000-000000000011',purchaseId='42000000-0000-4000-8000-000000000003',entitlementId='42000000-0000-4000-8000-000000000005';
 state.handle.mockResolvedValue(Response.json({}));
 const req=new Request('https://shell.test/store',{headers:{'X-Atum-Company-Store':'1'}}),ctx={params:Promise.resolve({companyId})};
 await catalog(new Request(req.url),ctx);
 expect(state.handle).toHaveBeenCalledWith(expect.any(Request),{kind:'company',action:'store-catalog',id:companyId});
 state.handle.mockClear();
 await catalog(req,ctx);await purchase(req,ctx);await inventory(req,ctx);await agents(req,ctx);await receipts(req,ctx);
 await recover(req,{params:Promise.resolve({companyId,purchaseId})});await cancel(req,{params:Promise.resolve({companyId,entitlementId})});
 expect(state.handle.mock.calls.map(c=>c[1])).toEqual([
  {kind:'company',action:'store-catalog',id:companyId},{kind:'company',action:'store-purchases',id:companyId},
  {kind:'company',action:'store-entitlements',id:companyId},{kind:'company',action:'store-agents',id:companyId},
  {kind:'company',action:'store-receipts',id:companyId},
  {kind:'company',action:'store-purchase',id:companyId,storeId:purchaseId},{kind:'company',action:'store-cancel',id:companyId,storeId:entitlementId},
 ]);
});
