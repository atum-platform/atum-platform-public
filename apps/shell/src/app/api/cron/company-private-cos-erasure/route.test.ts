// @vitest-environment node
import {afterEach,beforeEach,describe,expect,it,vi} from "vitest";

const state=vi.hoisted(()=>({authorized:true,fails:false,error:null as unknown,calls:0}));
vi.mock("server-only",()=>({}));
vi.mock("@/lib/cron-auth",()=>({isAuthorizedCronRequest:()=>state.authorized}));
vi.mock("@/lib/company-private-cos-erasure-runtime",()=>({runCompanyPrivateCosErasureSweep:async()=>{
  state.calls+=1;if(state.fails)throw state.error??Error("failed");return {claimed:1,fenced:1,localPending:1,backupPending:0,
    settlePending:0,settleRestarted:0,backupOverdue:0,completed:0,failed:0}}}));
import {GET,POST} from "./route";

describe("company private CoS erasure cron",()=>{
  beforeEach(()=>{state.authorized=true;state.fails=false;state.error=null;state.calls=0;delete process.env.ATUM_COMPANY_PRIVATE_COS_ERASURE_PAUSED});
  afterEach(()=>{vi.restoreAllMocks()});
  it("does not run without the existing cron bearer",async()=>{
    state.authorized=false;
    expect((await GET(new Request("https://atum.test/api/cron/company-private-cos-erasure"))).status).toBe(401);
    expect(state.calls).toBe(0);
  });
  it("returns aggregate counts only",async()=>{
    const response=await POST(new Request("https://atum.test/api/cron/company-private-cos-erasure"));
    expect(response.status).toBe(200);expect(await response.json()).toEqual({claimed:1,fenced:1,localPending:1,
      backupPending:0,settlePending:0,settleRestarted:0,backupOverdue:0,completed:0,failed:0});
  });
  it("does not claim or process any intent while paused",async()=>{
    process.env.ATUM_COMPANY_PRIVATE_COS_ERASURE_PAUSED="true";
    const response=await POST(new Request("https://atum.test/api/cron/company-private-cos-erasure"));
    expect(response.status).toBe(200);expect(await response.json()).toEqual({paused:true});
    expect(state.calls).toBe(0);
  });
  it("still requires the cron bearer while paused",async()=>{
    process.env.ATUM_COMPANY_PRIVATE_COS_ERASURE_PAUSED="true";state.authorized=false;
    expect((await POST(new Request("https://atum.test/api/cron/company-private-cos-erasure"))).status).toBe(401);
  });
  it("runs when the pause is any value other than true",async()=>{
    process.env.ATUM_COMPANY_PRIVATE_COS_ERASURE_PAUSED="false";
    expect((await POST(new Request("https://atum.test/api/cron/company-private-cos-erasure"))).status).toBe(200);
    expect(state.calls).toBe(1);
  });
  it("fails closed without leaking an intent or prefix and logs closed-enum phases",async()=>{
    const warn=vi.spyOn(console,"warn").mockImplementation(()=>{});
    const cases:Array<[Error,string,string]>=[
      [Error("home_erasure_not_configured"),"erasure_config","not_configured"],
      [Error("home_erasure_store_unavailable"),"erasure_store","store_unavailable"],
      [Error("home_erasure_claim_invalid"),"erasure_claim_validate","claim_invalid"],
      [Error("home_erasure_inventory_unavailable"),"erasure_inventory_validate","inventory_unavailable"],
      [Error("home_erasure_progress_refused"),"erasure_progress","progress_refused"],
      [Error("home_erasure_sts_unavailable"),"erasure_aws","sts_unavailable"],
      [Error("home_erasure_s3_unavailable"),"erasure_aws","s3_unavailable"],
      [Error("home_erasure_backup_unavailable service=ec2 status=503 code=InternalError message=AKIA1234567890123456 secret"),"erasure_aws","backup_unavailable"],
      [Error("unhandled leak user@example.com Bearer secret-token-value !room:atum.test"),"erasure_unknown","internal"],
    ];
    for(const [error,phase,code] of cases){
      warn.mockClear();
      state.fails=true;state.error=error;
      const response=await POST(new Request("https://atum.test/api/cron/company-private-cos-erasure"));
      expect(response.status).toBe(503);
      expect(await response.json()).toEqual({error:"erasure_unavailable"});
      expect(warn).toHaveBeenCalledWith("atum_private_cos_erasure_failure",{
        route:"cron/company-private-cos-erasure",
        operation:"sweep",
        phase,
        code,
        status:503,
      });
      const logged=JSON.stringify(warn.mock.calls);
      expect(logged).not.toMatch(/AKIA1234567890123456|user@example\.com|secret-token-value|!room:atum\.test/);
    }
  });
});
