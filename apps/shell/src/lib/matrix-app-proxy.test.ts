import assert from "node:assert/strict";
import { test } from "node:test";
import { MatrixAuthorityError, matrixDomainHandler, type MatrixAppProxyResource } from "./matrix-authority.ts";

const id = (n: number) => `13900000-0000-4000-8000-${String(n).padStart(12,"0")}`;
const owner = { issuer: "https://mas.example/", subject: "human", principal: id(1) };
const app = id(2), version = id(3), executorId = id(4);
const binding = { issuer: owner.issuer, action: "create", operationId: id(5), sessionId: "Session139",
  deviceId: "PROXY139", agentPrincipal: id(6), masUser: "MASproxy", userId: "@proxy:example",
  appId: app, installationId: id(7), appVersionId: version, linkEpoch: 1 };
const resource: MatrixAppProxyResource = { kind: "app-proxy", slug: "river", action: "executor" };
const input = { executorId, appVersionId: version, disclosureAccepted: true };
const invocation = { operation: "claim", executorId, roomId: "!room:example", eventId: "$request",
  requestHash: "a".repeat(64), senderDevice: "HUMAN139" };
const request = (body: unknown, method="POST", headers: Record<string,string>={}) => new Request("https://api.example/proxy", {
  method, headers: { authorization: "Bearer fixture-human", "content-type": "application/json", ...headers }, body: JSON.stringify(body),
});
// The proxy's own identity (0150): already bound by default, as for an operator-provisioned
// proxy; `provision` scripts the reservation, MAS user and binding for a new owner.
const bound = { state: "bound", agentPrincipal: binding.agentPrincipal, matrixUser: binding.userId };
function fixture(options: { enabled?: boolean; approved?: boolean; finish?: boolean; binding?: Record<string,unknown>;
  pending?: unknown; revokeFails?: boolean; sessionFails?: boolean; active?: boolean; missingApp?: boolean;
  provision?: { begin?: unknown; finish?: unknown; userFails?: boolean }; displayName?: string }={}) {
  const calls: Array<{name:string;args:any}>=[];
  const events: Array<{event:string;fields:Record<string,unknown>}>=[];
  const lines503: Array<Record<string,unknown>>=[];
  const handle=matrixDomainHandler({issuer:owner.issuer,nativeClientId:"native"}, {
    async userStatus() { return "active"; },
    async introspect() { return {active:options.active??true,client_id:"native",token_type:"access_token",sub:owner.subject,
      scope:"openid",nbf:Date.now()/1000-10,exp:Date.now()/1000+60}; },
    async session(action,args) {
      calls.push({name:action,args});
      if(options.sessionFails || action==="revoke" && options.revokeFails) throw Error("hidden credential detail");
      return {data:{id:"Session139",attributes:{access_token:"fixture-proxy-secret",expires_at:new Date(Date.now()+3500000).toISOString()}}};
    },
    async agentUser(username,displayName) {
      calls.push({name:"agentUser",args:{username,displayName}});
      if(!options.provision) throw new Error("unexpected provisioning");
      if(options.provision.userFails) throw new Error("hidden provider detail");
      return {id:"01MASPROXY",matrixUser:`@${username}:example`};
    },
  },async(name,args)=>{
    calls.push({name,args});
    if(name==="matrix_resolve_principal") return owner;
    if(name==="matrix_executor_mas_binding") return { ...binding, ...options.binding, appId: app };
    if(name==="matrix_app_proxy_provision_begin") return options.provision ? options.provision.begin : bound;
    if(name==="matrix_app_proxy_provision_finish") return options.provision?.finish;
    if(name==="matrix_app_executor_begin") return {...binding,...options.binding,...(args.p_action==="revoke"?{action:"revoke"}:{})};
    if(name==="matrix_executor_finish") return options.finish??true;
    if(name==="matrix_app_proxy_revocations") return options.pending??{executors:[],knownPending:0,unknownPending:0};
    return {state:"unknown"};
  },async()=>({state:"unlinked"}),undefined,{
    enabled:()=>options.enabled??true,knownAppId:slug=>slug==="river" && !options.missingApp?app:null,
    resolveVersion:async()=>options.approved===false?null:{appId:app,appVersionId:version,
      ...(options.displayName===undefined?{}:{displayName:options.displayName})},
  },undefined,(event,fields)=>{ if(event==="atum_matrix_503"){lines503.push(fields);return;} events.push({event,fields}); });
  return {handle,calls,events,lines503};
}
test("proxy enrollment uses introspected owner and approved app; shared finish returns native-only credentials",async()=>{
  const f=fixture(); const response=await f.handle(request(input),resource);
  assert.equal(response.status,200); const result=await response.json();
  assert.equal(result.principal,owner.principal); assert.equal(result.agentPrincipal,binding.agentPrincipal);
  assert.equal(result.appId,app); assert.equal(result.linkEpoch,1); assert.equal(result.accessToken,"fixture-proxy-secret");
  assert.equal(response.headers.get("cache-control"),"no-store");
  assert.deepEqual(f.calls.find(c=>c.name==="matrix_app_executor_begin")?.args,
    {p_owner:owner.principal,p_app:app,p_version:version,p_executor:executorId,p_action:"enroll"});
  assert.ok(!f.calls.some(c=>c.name==="matrix_executor_begin"));
});
test("proxy grant requires exact version, explicit disclosure, native token and closed field allowlist",async()=>{
  for(const patch of [{disclosureAccepted:false},{disclosureAccepted:undefined},{appVersionId:undefined},
    {appVersionId:id(99)},{executorId:"bad"},{owner:id(99)},{payer:id(99)},{agentPrincipal:id(99)},{appId:id(99)}]) {
    const f=fixture(); const r=await f.handle(request({...input,...patch}),resource);
    assert.ok([400,403].includes(r.status)); assert.ok(!f.calls.some(c=>c.name==="create"));
  }
  for(const options of [{enabled:false},{approved:false},{active:false}]) {
    const f=fixture(options); assert.ok([401,403,503].includes((await f.handle(request(input),resource)).status));
    assert.ok(!f.calls.some(c=>c.name==="matrix_app_executor_begin"));
  }
  const f=fixture(); assert.equal((await f.handle(request(input,"POST",{origin:"https://api.example"}),resource)).status,403);
  assert.equal(f.calls.length,0);
});
test("failed app finish and mismatched binding compensate the known MAS session through the same app revoker",async()=>{
  for(const options of [{finish:false},{binding:{linkEpoch:0}},{binding:{installationId:"bad"}}]) {
    const f=fixture(options); const r=await f.handle(request(input),resource);
    assert.equal(r.status,503); assert.doesNotMatch(await r.text(),/fixture-proxy-secret|credential/);
    assert.ok(f.calls.some(c=>c.name==="revoke"));
    const revoker=f.calls.filter(c=>c.name==="matrix_app_executor_begin").at(-1);
    assert.equal(revoker?.args.p_app,app); assert.equal(revoker?.args.p_action,"revoke");
  }
  const mismatched = fixture({binding:{appId:id(99)}});
  assert.equal((await mismatched.handle(request(input),resource)).status,503);
  assert.ok(!mismatched.calls.some(c=>c.name==="create" || c.name==="rotate"), "changed canonical binding issues no session");
});
test("uncertain create is not retried; failed rotation revokes known session",async()=>{
  const first=fixture({sessionFails:true}); assert.equal((await first.handle(request(input),resource)).status,503);
  assert.equal(first.calls.filter(c=>c.name==="create").length,1);
  assert.equal(first.calls.filter(c=>c.name==="matrix_app_executor_begin").length,1);
  const rotated=fixture({sessionFails:true,binding:{action:"rotate"}});
  assert.equal((await rotated.handle(request(input),resource)).status,503);
  assert.ok(rotated.calls.some(c=>c.name==="revoke"));
});
test("DELETE remains available with proxies disabled and app unavailable",async()=>{
  const f=fixture({enabled:false,approved:false});
  assert.equal((await f.handle(request({executorId},"DELETE"),resource)).status,204);
  assert.deepEqual(f.calls.find(c=>c.name==="matrix_app_executor_begin")?.args,
    {p_owner:owner.principal,p_app:app,p_version:null,p_executor:executorId,p_action:"revoke"});
  assert.ok(f.calls.some(c=>c.name==="matrix_executor_revoked"));
});
test("app mutations use strict existing invocation shape; recovery is read-only and flag independent",async()=>{
  const target={...resource,action:"invocation" as const}; const f=fixture();
  assert.equal((await f.handle(request(invocation),target)).status,200);
  const requeue={...invocation,operation:"requeue",invocationId:id(77),effect:"none",tools:[]};
  const refused=fixture(); assert.equal((await refused.handle(request(requeue),target)).status,400);
  assert.ok(!refused.calls.some(c=>c.name==="matrix_app_invocation"),"an app proxy cannot requeue");
  assert.deepEqual(f.calls.at(-1),{name:"matrix_app_invocation",args:{p_owner:owner.principal,p_app:app,p_input:invocation,p_version:version}});
  for(const patch of [{payer:id(99)},{appId:id(99)},{linkEpoch:99},{requestHash:"bad"},{roomId:"bad"}])
    assert.equal((await fixture().handle(request({...invocation,...patch}),target)).status,400);
  const recover={operation:"recover",roomId:invocation.roomId,eventId:invocation.eventId,requestHash:invocation.requestHash};
  const offline=fixture({enabled:false,approved:false}); assert.equal((await offline.handle(request(recover),target)).status,200);
  assert.equal(offline.calls.at(-1)?.name,"matrix_app_invocation_result");
  assert.ok(!offline.calls.some(c=>c.name==="create" || c.name==="matrix_app_invocation"));
});
test("disconnect drains only known pending app executors and does not disguise remote failure",async()=>{
  const target={kind:"app" as const,slug:"river",action:"disconnect" as const};
  const f=fixture({enabled:false,approved:false,pending:{executors:[executorId],knownPending:1,unknownPending:0}});
  const done=await f.handle(request({}),target); assert.equal(done.status,200);
  assert.deepEqual(await done.json(),{state:"unlinked",proxyCleanup:"complete"});
  assert.ok(f.calls.some(c=>c.name==="revoke"));
  for(const options of [{missingApp:true},{pending:{executors:[executorId],knownPending:1,unknownPending:0},revokeFails:true},
    {pending:"bad"},{pending:{executors:["bad"],knownPending:1,unknownPending:0}},
    {pending:{executors:Array.from({length:9},(_,i)=>id(20+i)),knownPending:9,unknownPending:0}}]) {
    const blocked=fixture(options); const response=await blocked.handle(request({}),target);
    assert.equal(response.status,200); assert.deepEqual(await response.json(),{state:"unlinked",proxyCleanup:"unconfirmed"});
    assert.ok(blocked.calls.filter(c=>c.name==="revoke").length<=8);
  }
  const unknown=fixture({pending:{executors:[],knownPending:0,unknownPending:1}});
  assert.deepEqual(await (await unknown.handle(request({}),target)).json(),{state:"unlinked",proxyCleanup:"pending"});
  assert.ok(!unknown.calls.some(c=>c.name==="revoke"));
});
test("a new owner's proxy identity is provisioned once, from the reservation, before its executor enrolls",async()=>{
  const username="agent-0123456789abcdef0123";
  const f=fixture({displayName:"River",provision:{begin:{state:"create",username},
    finish:{state:"bound",agentPrincipal:binding.agentPrincipal,matrixUser:`@${username}:example`}}});
  const response=await f.handle(request(input),resource);
  assert.equal(response.status,200);
  assert.equal((await response.json()).agentPrincipal,binding.agentPrincipal);
  assert.deepEqual(f.calls.map(c=>c.name),["matrix_resolve_principal","matrix_app_proxy_provision_begin","agentUser",
    "matrix_app_proxy_provision_finish","matrix_executor_mas_binding","matrix_app_executor_begin","create","matrix_executor_finish"]);
  assert.deepEqual(f.calls[1]?.args,{p_owner:owner.principal,p_app:app},"only the introspected owner and the registry's app");
  assert.deepEqual(f.calls[2]?.args,{username,displayName:"River"},"the reserved account, named as the app");
  assert.deepEqual(f.calls[3]?.args,{p_owner:owner.principal,p_app:app,p_issuer:owner.issuer,p_mas_user:"01MASPROXY",
    p_matrix_user:`@${username}:example`});
  assert.deepEqual(f.events,[]);
});
test("an existing binding, operator-made or earlier, is reused without reprovisioning its MAS user",async()=>{
  const f=fixture(); assert.equal((await f.handle(request(input),resource)).status,200);
  assert.ok(!f.calls.some(c=>c.name==="agentUser" || c.name==="matrix_app_proxy_provision_finish"));
  assert.deepEqual(f.calls.find(c=>c.name==="matrix_app_proxy_provision_begin")?.args,{p_owner:owner.principal,p_app:app});
});
test("without the owner's own ready link nothing is provisioned or enrolled",async()=>{
  const calls: string[]=[];
  const handle=matrixDomainHandler({issuer:owner.issuer,nativeClientId:"native"},{
    async userStatus(){throw new Error("unexpected status");},
    async introspect(){return {active:true,client_id:"native",token_type:"access_token",sub:owner.subject,scope:"openid",
      nbf:Date.now()/1000-10,exp:Date.now()/1000+60};},
    async session(action){calls.push(action); throw new Error("unexpected session");},
    async agentUser(){calls.push("agentUser"); throw new Error("unexpected provisioning");},
  },async name=>{
    calls.push(name);
    if(name==="matrix_resolve_principal") return owner;
    // As the domain server maps SQL matrix_denied.
    if(name==="matrix_app_proxy_provision_begin") throw new MatrixAuthorityError(403);
    throw new Error(`unexpected ${name}`);
  },undefined,undefined,{enabled:()=>true,knownAppId:()=>app,resolveVersion:async()=>({appId:app,appVersionId:version})});
  assert.equal((await handle(request(input),resource)).status,403);
  assert.deepEqual(calls,["matrix_resolve_principal","matrix_app_proxy_provision_begin"]);
});
test("an unconfirmed MAS create or an unusable binding stops before enrollment, without leaking provider detail",async()=>{
  const username="agent-0123456789abcdef0123";
  const failed=fixture({provision:{begin:{state:"create",username},userFails:true}});
  const response=await failed.handle(request(input),resource);
  assert.equal(response.status,503); assert.doesNotMatch(await response.text(),/hidden|agent-0123/);
  assert.ok(!failed.calls.some(c=>c.name==="matrix_app_proxy_provision_finish" || c.name==="matrix_app_executor_begin"));
  assert.deepEqual(failed.events,[{event:"atum_matrix_provision_pending",fields:{kind:"app",reason:"mas_user_unconfirmed"}}]);
  for(const provision of [{begin:{state:"create"}},{begin:{state:"create",username},finish:{state:"create"}},
    {begin:{state:"create",username},finish:{state:"bound",agentPrincipal:"bad",matrixUser:"@x:example"}},{begin:null}]) {
    const f=fixture({provision});
    assert.equal((await f.handle(request(input),resource)).status,503);
    assert.ok(!f.calls.some(c=>c.name==="matrix_app_executor_begin"));
  }
});
test("withdrawal never provisions, and the name falls back to the registry slug",async()=>{
  const f=fixture({enabled:false,approved:false});
  assert.equal((await f.handle(request({executorId},"DELETE"),resource)).status,204);
  assert.ok(!f.calls.some(c=>c.name.startsWith("matrix_app_proxy_provision")));
  const username="agent-0123456789abcdef0123";
  const named=fixture({provision:{begin:{state:"create",username},
    finish:{state:"bound",agentPrincipal:binding.agentPrincipal,matrixUser:`@${username}:example`}}});
  assert.equal((await named.handle(request(input),resource)).status,200);
  assert.deepEqual(named.calls.find(c=>c.name==="agentUser")?.args,{username,displayName:"river"});
});
test("a registry name that is not plain text of 1-120 characters never reaches MAS; the slug does",async()=>{
  const username="agent-0123456789abcdef0123";
  for(const displayName of [""," River","River ","R".repeat(121),"Riv\u0000er","Riv\ner","Riv\u007fer"]) {
    const f=fixture({displayName,provision:{begin:{state:"create",username},
      finish:{state:"bound",agentPrincipal:binding.agentPrincipal,matrixUser:`@${username}:example`}}});
    assert.equal((await f.handle(request(input),resource)).status,200,JSON.stringify(displayName));
    assert.deepEqual(f.calls.find(c=>c.name==="agentUser")?.args,{username,displayName:"river"},JSON.stringify(displayName));
  }
  const exact=fixture({displayName:"R".repeat(120),provision:{begin:{state:"create",username},
    finish:{state:"bound",agentPrincipal:binding.agentPrincipal,matrixUser:`@${username}:example`}}});
  assert.equal((await exact.handle(request(input),resource)).status,200);
  assert.equal(exact.calls.find(c=>c.name==="agentUser")?.args.displayName,"R".repeat(120));
});
