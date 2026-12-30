import assert from "node:assert/strict";
import { test } from "node:test";
import { credentialDigest } from "./cloud-execution-authority.ts";
import { matrixCloudController } from "./matrix-cloud-controller.ts";
import type { MasAuthority, Rpc } from "./matrix-authority.ts";

const controller="22800000-0000-4000-8000-000000000001";
const executor="22800000-0000-4000-8000-000000000002";
const owner="22800000-0000-4000-8000-000000000003";
const agent="22800000-0000-4000-8000-000000000004";
const issuer="https://mas.test/";
const token="r".repeat(43);
const path=["executors",executor,"routines"];

function request(query="",method="GET") {
  return new Request(`https://api.test/api/matrix/v1/cloud/controller/executors/${executor}/routines${query}`,{
    method,headers:{authorization:`Bearer ${token}`,"x-atum-controller":controller,
      ...(method==="GET"?{}:{"content-type":"application/json"})},
    ...(method==="GET"?{}:{body:"{}"}),
  });
}

const routine={
  scheduleId:"ar_22800000000040008000000000000005",
  definitionDigest:"a".repeat(64),nextOccurrenceAt:1_800_000_000_000,
  catchupWindowMs:7_200_000,title:"Morning brief",prompt:"Summarize my priorities.",notifications:true,
};

function fixture() {
  const calls:Array<{name:string;args:Record<string,unknown>}>=[];
  const state:{result:unknown;status:"active"|"locked"|"deactivated";allowed:boolean}={
    result:{profile:"atum.controller-routines/1",agentPrincipal:agent,legacyState:"clear",routines:[routine]},
    status:"active",allowed:true,
  };
  const rpc:Rpc=async(name,args)=>{
    calls.push({name,args});
    if(name==="cloud_controller_mas_binding")return {kind:"cloud",issuer,ownerPrincipal:owner,
      agentPrincipal:agent,masUser:"AGENT",ownerMasUser:"OWNER",deviceId:"CLOUD"};
    if(name==="cloud_controller_agent_routines")return state.result;
    if(name==="cloud_controller_agent_routine_inventory")return {
      profile:"atum.controller-routine-inventory/1",state:"clear",legacyCount:0,generation:7};
    throw new Error(`unexpected RPC ${name}`);
  };
  const mas:MasAuthority={
    introspect:async()=>{throw new Error("unused");},agentUser:async()=>{throw new Error("unused");},
    session:async()=>{throw new Error("unused");},
    userStatus:async({masUser})=>{calls.push({name:`status:${masUser}`,args:{}});return state.status;},
  };
  return {state,calls,handle:matrixCloudController({issuer},mas,rpc,()=>true,()=>state.allowed)};
}

test("the controller reads the exact bounded routine feed after live participant checks",async()=>{
  const f=fixture(),response=await f.handle(request(),path);
  assert.equal(response.status,200);
  assert.deepEqual(await response.json(),f.state.result);
  assert.deepEqual(f.calls,[
    {name:"cloud_controller_mas_binding",args:{p_controller:controller,p_executor:executor,
      p_credential_digest:credentialDigest(token)}},
    {name:"status:OWNER",args:{}},{name:"status:AGENT",args:{}},
    {name:"cloud_controller_agent_routines",args:{p_controller:controller,p_executor:executor,
      p_credential_digest:credentialDigest(token)}},
  ]);
});

test("the controller preserves the brief and roundup in the same feed",async()=>{
  const f=fixture();
  f.state.result={profile:"atum.controller-routines/1",agentPrincipal:agent,legacyState:"clear",routines:[
    routine,{...routine,scheduleId:"ar_22800000000040008000000000000006",title:"Weekly roundup"},
  ]};
  const response=await f.handle(request(),path);
  assert.equal(response.status,200);
  assert.deepEqual(await response.json(),f.state.result);
});

test("routine feed output is closed, agent-bound and duplicate-free",async()=>{
  const invalid:unknown[]=[
    null,{profile:"atum.controller-routines/1",agentPrincipal:owner,legacyState:"clear",routines:[routine]},
    {profile:"atum.controller-routines/1",agentPrincipal:agent,legacyState:"clear",routines:[routine],owner},
    {profile:"atum.controller-routines/1",agentPrincipal:agent,legacyState:"clear",routines:[routine,routine]},
    {profile:"atum.controller-routines/1",agentPrincipal:agent,legacyState:"bad",routines:[routine]},
    {profile:"atum.controller-routines/1",agentPrincipal:agent,legacyState:"clear",routines:[{...routine,scheduleId:"raw cron"}]},
    {profile:"atum.controller-routines/1",agentPrincipal:agent,legacyState:"clear",routines:[{...routine,nextOccurrenceAt:-1}]},
    {profile:"atum.controller-routines/1",agentPrincipal:agent,legacyState:"clear",routines:[{...routine,catchupWindowMs:1}]},
    {profile:"atum.controller-routines/1",agentPrincipal:agent,legacyState:"clear",routines:[{...routine,prompt:"x".repeat(65_537)}]},
    {profile:"atum.controller-routines/1",agentPrincipal:agent,legacyState:"clear",routines:[{...routine,notifications:"true"}]},
  ];
  for(const result of invalid) {
    const f=fixture();f.state.result=result;
    const response=await f.handle(request(),path);
    assert.equal(response.status,503,JSON.stringify(result)?.slice(0,100));
    assert.deepEqual(await response.json(),{error:"matrix_503",details:{reason:"store_unavailable"}});
  }
});

test("routine feed refuses query, body, inactive participants and withdrawn controller policy",async()=>{
  const query=fixture();assert.equal((await query.handle(request("?owner=forged"),path)).status,400);
  assert.deepEqual(query.calls,[]);
  const post=fixture();assert.equal((await post.handle(request("","POST"),path)).status,400);
  assert.deepEqual(post.calls,[]);
  const locked=fixture();locked.state.status="locked";
  assert.equal((await locked.handle(request(),path)).status,403);
  const denied=fixture();denied.state.allowed=false;
  assert.equal((await denied.handle(request(),path)).status,403);
});

test("controller inventory reports only bounded legacy schedule identities",async()=>{
  const body={profile:"atum.controller-routine-inventory/1",generation:7,
    schedules:[{scheduleId:"legacy_brief",definitionDigest:"b".repeat(64)}]};
  const inventoryRequest=(value:unknown)=>new Request(
    `https://api.test/api/matrix/v1/cloud/controller/executors/${executor}/routines/inventory`,{
      method:"POST",headers:{authorization:`Bearer ${token}`,"x-atum-controller":controller,
        "content-type":"application/json"},body:JSON.stringify(value)});
  const f=fixture();
  const response=await f.handle(inventoryRequest(body),["executors",executor,"routines","inventory"]);
  assert.equal(response.status,200);
  assert.deepEqual(f.calls.at(-1),{name:"cloud_controller_agent_routine_inventory",args:{
    p_controller:controller,p_executor:executor,p_credential_digest:credentialDigest(token),p_input:body}});
  for(const invalid of [{...body,owner},{...body,generation:-1},{...body,schedules:[...body.schedules,...body.schedules]},
    {...body,schedules:[{scheduleId:"raw cron",definitionDigest:"b".repeat(64)}]}]) {
    const bad=fixture();
    assert.equal((await bad.handle(inventoryRequest(invalid),["executors",executor,"routines","inventory"])).status,400);
    assert.deepEqual(bad.calls,[]);
  }
});
