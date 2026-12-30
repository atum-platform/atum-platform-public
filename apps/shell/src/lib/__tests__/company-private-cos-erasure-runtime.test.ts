import {describe,it,expect,vi} from "vitest";
vi.mock("server-only",()=>({}));
vi.mock("../supabase/service.ts",()=>({createServiceRoleClient:()=>null}));
import {createCompanyPrivateCosErasureAuthority} from "../company-private-cos-erasure-runtime.ts";
import type {HomeErasureItem} from "../company-private-cos-erasure-worker.ts";

describe("native erasure runtime RPC boundary",()=>{
  const item={erasureId:"33000000-0000-4000-8000-000000000001",nativeRequired:true,nativeInventory:null} as HomeErasureItem;
  it("claims native-required state rather than silently using a pre-0470 response",async()=>{
    const rpc=vi.fn(async()=>({schemaVersion:1,items:[item]}));
    const authority=createCompanyPrivateCosErasureAuthority(rpc);
    expect(await authority.claim("worker")).toEqual([item]);
    expect(rpc).toHaveBeenCalledWith("company_private_cos_erasure_claim",{p_worker:"worker",p_limit:1});
    rpc.mockResolvedValue({schemaVersion:1,items:[{...item,nativeRequired:undefined}]} as any);
    await expect(authority.claim("worker")).rejects.toThrow("claim_invalid");
  });
  it("refresh carries unresolved discoveries and refuses unavailable inventory",async()=>{
    const unknown={runtime:null,item:{kind:"derived",ref:"unknown"}};
    const rpc=vi.fn(async()=>({nativeRequired:true,nativeInventory:null,nativeUnexpectedItems:[unknown]}));
    const authority=createCompanyPrivateCosErasureAuthority(rpc);
    expect((await authority.refresh!(item)).nativeUnexpectedItems).toEqual([unknown]);
    rpc.mockResolvedValue(null as any);
    await expect(authority.refresh!(item)).rejects.toThrow("inventory_unavailable");
  });
  it("a refused/pending completion or RPC domain error is never reported as complete",async()=>{
    for(const response of [null,{_error:"matrix_denied"},{state:"fenced_pending"}]){
      const authority=createCompanyPrivateCosErasureAuthority(async()=>response);
      await expect(authority.progress("worker",{operation:"complete",erasureId:item.erasureId})).rejects.toThrow("progress_refused");
    }
    const authority=createCompanyPrivateCosErasureAuthority(async()=>({state:"verified_complete"}));
    await expect(authority.progress("worker",{operation:"complete",erasureId:item.erasureId})).resolves.toBeUndefined();
  });
});
