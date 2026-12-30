// @vitest-environment node
import { afterEach, beforeEach, expect, it, vi } from "vitest";
const state=vi.hoisted(()=>({ rpc: vi.fn() }));
vi.mock("server-only",()=>({}));
vi.mock("@/lib/supabase/service",()=>({createServiceRoleClient:()=>({schema:()=>({rpc:state.rpc})})}));
import { linkInitiationTokenHash } from "@/lib/link-initiation";
import { claimTokenHash } from "@/lib/claims";
import { POST } from "./route";
const principal="13600000-0000-4000-8000-000000000001", initiation_id="13600000-0000-4000-8000-000000000002";
const token="T".repeat(43);
const redirect_uri=`http://127.0.0.1:54321/atum/app-link/${"P".repeat(43)}`;
const request=(origin="https://atum.example",body: unknown={claim_token:token})=>new Request("https://atum.example/api/identity/claims/matrix-handoff",{
 method:"POST",headers:{origin,"content-type":"application/json"},body:JSON.stringify(body)});
beforeEach(()=>{
 vi.stubEnv("ATUM_MATRIX_DOMAIN_ENABLED","true"); vi.stubEnv("ATUM_LINK_INITIATION_ENABLED","true");
 vi.stubEnv("ATUM_MATRIX_APP_LINKS_ENABLED","true");
 state.rpc.mockReset().mockResolvedValue({data:{redirect_uri,initiation_id},error:null});
});
afterEach(()=>vi.unstubAllEnvs());
it("does not enable app handoff just because Matrix identity is enabled",async()=>{
 vi.stubEnv("ATUM_MATRIX_APP_LINKS_ENABLED","");
 expect((await POST(request())).status).toBe(400); expect(state.rpc).not.toHaveBeenCalled();
});
it("derives the transaction from the claim, and delivers a fresh code only to loopback",async()=>{
 const response=await POST(request()); expect(response.status).toBe(200);
 const body=await response.json(); expect(Object.keys(body)).toEqual(["redirect"]);
 const url=new URL(body.redirect); const code=url.searchParams.get("code")!;
 expect(url.origin+url.pathname).toBe(redirect_uri); expect(url.searchParams.get("initiation_id")).toBe(initiation_id);
 expect(code).toMatch(/^[A-Za-z0-9_-]{43}$/); expect(body.redirect).not.toContain(token);
 expect(state.rpc).toHaveBeenCalledExactlyOnceWith("matrix_attach_app_claim",{candidate_token_hash:claimTokenHash(token),candidate_return_code_hash:linkInitiationTokenHash(code)});
 expect(response.headers.get("cache-control")).toBe("private, no-store");
 const next=await (await POST(request())).json(); expect(next.redirect).not.toBe(body.redirect);
});
it("emits the iOS associated-domain return in canonical query order",async()=>{
 const ios=`https://api.atumplatform.com/atum/app-link/${"I".repeat(43)}`;
 state.rpc.mockResolvedValue({data:{redirect_uri:ios,initiation_id},error:null});
 const response=await POST(request()); expect(response.status).toBe(200);
 const body=await response.json();
 expect(body.redirect).toMatch(new RegExp(`^${ios.replaceAll(".","\\.")}\\?code=[A-Za-z0-9_-]{43}&initiation_id=${initiation_id}$`));
});
it("cross-origin and caller-selected identity or initiation cannot grant",async()=>{
 expect((await POST(request("https://evil.example"))).status).toBe(400);
 expect((await POST(request(undefined,{claim_token:token,principal}))).status).toBe(400);
 expect((await POST(request(undefined,{claim_token:token,initiation_id}))).status).toBe(400);
 expect(state.rpc).not.toHaveBeenCalled();
});
it("database misses, rate limits and exceptions never disclose a token or pretend completion",async()=>{
 for(const result of [{data:false,error:null},{data:null,error:{message:"rate_limit"}}]){
  state.rpc.mockResolvedValue(result); const response=await POST(request()); expect(response.status).toBe(400); expect(await response.text()).toBe('{"error":"handoff_unavailable"}');
 }
 state.rpc.mockRejectedValue(Error("secret detail")); expect((await POST(request())).status).toBe(400);
});
it("refuses corrupt or foreign database redirects",async()=>{
 for(const redirect of ["https://evil.test/",redirect_uri+"?next=evil",redirect_uri.replace("54321","65536")]) {
  state.rpc.mockResolvedValue({data:{redirect_uri:redirect,initiation_id},error:null});
  expect((await POST(request())).status).toBe(400);
 }
});
