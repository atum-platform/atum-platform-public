import {test} from "node:test";
import assert from "node:assert/strict";
import {matrixCloudController} from "./matrix-cloud-controller.ts";
import {matrixCloudDomain} from "./matrix-cloud-domain.ts";
import {readerVerificationInput,readerVerificationResult} from "./cloud-reader-verification.ts";
import type {DomainIdentity,MasAuthority} from "./matrix-authority.ts";

const id="17000000-0000-4000-8000-000000000001", enrollment="17000000-0000-4000-8000-000000000002";
const owner:DomainIdentity={principal:"17000000-0000-4000-8000-000000000003",issuer:"https://auth.test/",subject:"HUMAN"};
const input={flowId:"actual-flow",decimal:[1000,9191,4000]};
const view=()=>({verification:{flowId:input.flowId,expiresAt:Date.now()+60000,state:"pending"}});
const ownerView=()=>({verification:{...view().verification,ownerDevice:"OWNER",deviceId:"ATUM_COMPANION_"+id,decimal:input.decimal}});
function request(body?:unknown) {
  return new Request("https://api.test/cloud",{method:body ? "POST":"GET",headers:{authorization:"Bearer "+"c".repeat(43),"x-atum-controller":id,
    ...(body ? {"content-type":"application/json"}: {})},...(body ? {body:JSON.stringify(body)}:{})});
}
function mas(status="active"):MasAuthority {
  return {introspect:async()=>null,agentUser:async()=>({id:"",matrixUser:""}),userStatus:async()=>status as "active",session:async()=>{throw Error("unexpected session mint")}};
}
test("SAS typed boundary refuses extra authority, invalid tuples and private result fields",()=>{
  for(const bad of [{...input,trusted:true},{...input,flowId:123},{...input,decimal:[999,1000,1000]},{...input,decimal:[1000,9192,1000]},{...input,decimal:[1000,1000]}])
    assert.throws(()=>readerVerificationInput(bad,false));
  assert.throws(()=>readerVerificationResult({verification:{...view().verification,token:"private"}},false));
  assert.throws(()=>readerVerificationResult(ownerView(),false));
  assert.doesNotThrow(()=>readerVerificationResult(ownerView(),true,"OWNER"));
});
test("controller verification checks current human status and submits only its credential-bound receipt",async()=>{
  const calls:Array<{name:string,args:Record<string,unknown>}>=[];
  const handle=matrixCloudController({issuer:owner.issuer},mas(),async(name,args)=>{
    calls.push({name,args});
    if(name==="cloud_controller_mas_binding")return {kind:"owner_reader",issuer:owner.issuer,ownerPrincipal:owner.principal,agentPrincipal:null,masUser:owner.subject,deviceId:"ATUM_COMPANION_"+id};
    assert.equal(name,"cloud_controller_reader_verification");return view();
  },()=>true);
  assert.equal((await handle(request(input),["executors",id,"reader-verification"])).status,200);
  assert.deepEqual(calls.at(-1)?.args.p_input,input);
  assert.equal(calls.at(-1)?.args.p_controller,id);
  assert.equal(String(calls.at(-1)?.args.p_credential_digest).length,64);
  assert.equal((await handle(request(),["executors",id,"reader-verification"])).status,200);
  assert.equal(calls.at(-1)?.args.p_input,null);
});
test("suspended owner cannot publish or read a verification receipt",async()=>{
  const calls:string[]=[];
  const handle=matrixCloudController({issuer:owner.issuer},mas("locked"),async(name)=>{
    calls.push(name);return {kind:"owner_reader",issuer:owner.issuer,ownerPrincipal:owner.principal,agentPrincipal:null,masUser:owner.subject,deviceId:"ATUM_COMPANION_"+id};
  },()=>true);
  assert.equal((await handle(request(input),["executors",id,"reader-verification"])).status,403);
  assert.deepEqual(calls,["cloud_controller_mas_binding","matrix_suspend_mas_participant"]);
});
test("owner comparison uses introspected principal and cannot mint a session",async()=>{
  const calls:Array<{name:string,args:Record<string,unknown>}>=[];
  const handle=matrixCloudDomain(async(name,args)=>{calls.push({name,args});return ownerView()},{enabled:()=>true,mas:()=>mas()});
  const native={...input,ownerDevice:"OWNER"};
  const response=await handle(owner,request(native),{kind:"cloud-enrollment",id:enrollment,action:"verification"});
  assert.equal(response.status,200);
  assert.deepEqual(calls,[{name:"cloud_owner_reader_verification",args:{p_owner:owner.principal,p_enrollment:enrollment,p_input:native}}]);
  assert.equal(response.headers.get("cache-control"),"no-store");
});
