import {test} from "node:test";
import assert from "node:assert/strict";
import {matrixCloudController} from "./matrix-cloud-controller.ts";
import {matrixCloudResource} from "./matrix-cloud-routes.ts";
import type {MasAuthority} from "./matrix-authority.ts";
import {cloudRpcError} from "./cloud-execution-authority.ts";
const controller="15800000-0000-4000-8000-000000000001";
const executor="15800000-0000-4000-8000-000000000002";
const owner="15800000-0000-4000-8000-000000000003";
const agent="15800000-0000-4000-8000-000000000004";
const operation="15800000-0000-4000-8000-000000000005";
const issuer="https://auth.test/";
const binding={kind:"cloud" as const,issuer,ownerPrincipal:owner,agentPrincipal:agent,masUser:"AGENT",ownerMasUser:"HUMAN",userId:"@agent:test",deviceId:"DEVICE"};
function request(path:string,body?:unknown,headers:Record<string,string>={}) {
  return new Request("https://api.test/"+path,{method:body===undefined?"GET":"POST",
    headers:{authorization:"Bearer "+"c".repeat(43),"x-atum-controller":controller,
      ...(body===undefined?{}:{"content-type":"application/json"}),...headers},
    ...(body===undefined?{}:{body:JSON.stringify(body)})});
}
function assistantRoomState(roomId:string, ownerId="@canonical-human:test", agentId="@agent:test") {
  assert.equal(typeof roomId,"string");
  return {state:[
    {type:"m.room.create",state_key:"",sender:agentId,content:{type:"io.atum.assistant"}},
    {type:"m.room.join_rules",state_key:"",sender:agentId,content:{join_rule:"invite"}},
    {type:"m.room.member",state_key:ownerId,sender:ownerId,content:{membership:"join"}},
    {type:"m.room.member",state_key:agentId,sender:agentId,content:{membership:"join"}},
  ]};
}
function fixture(options:{inactive?:boolean;finish?:boolean;unknown?:boolean;action?:"create"|"rotate";sessionId?:string;expiresAt?:string;reader?:boolean;google?:boolean;group?:boolean;
  roomState?:unknown;roomStateFailure?:boolean;roomVerifier?:boolean}={}) {
  const calls:string[]=[], rpcCalls:Array<{name:string;args:Record<string,unknown>}>=[], sessions:string[]=[];
  const mas:MasAuthority={introspect:async()=>null,agentUser:async()=>({id:"",matrixUser:""}),
    userMatrixId:async({masUser})=>masUser==="AGENT"?"@agent:test":"@canonical-human:test",
    ...(options.roomVerifier===false?{}:{synapseRoomState:async(roomId:string)=>{
      if(options.roomStateFailure)throw Error("synapse unavailable");
      return options.roomState===undefined?assistantRoomState(roomId):options.roomState;
    }}),
    userStatus:async()=>options.inactive?"locked":"active",
    session:async(action)=>{sessions.push(action); if(options.unknown && action!=="revoke")throw Error("private provider failure");
      return action==="revoke"?null:{data:{id:options.sessionId??"SESSION",attributes:{access_token:"private-access",expires_at:options.expiresAt??new Date(Date.now()+60000).toISOString()}}};},
  };
  const rpc=async(name:string,args:Record<string,unknown>)=>{
    calls.push(name);rpcCalls.push({name,args});
    assert.equal("p_credential_digest" in args ? String(args.p_credential_digest).length : 64,64);
    const current=options.reader?{issuer,kind:"owner_reader",ownerPrincipal:owner,agentPrincipal:null,masUser:"HUMAN",ownerMasUser:"HUMAN",deviceId:"COMPANION"}:binding;
    if(name==="cloud_controller_mas_binding")return current;
    if(name==="cloud_controller_session_begin")return {...(options.reader?{issuer,kind:"owner_reader",masUser:"HUMAN",deviceId:"COMPANION"}:current),action:options.action??"create",operationId:operation,
      ...(options.action==="rotate"?{sessionId:"ORIGINAL"}:{})};
    if(name==="cloud_controller_session_finish")return options.finish!==false;
    if(name==="cloud_owner_reader_authorization")return {executorId:executor,deviceId:"COMPANION",readAllowed:true,validUntil:Date.now()+1000};
    if(name==="cloud_controller_assignments")return {assignments:[{executorId:executor,_ownerIssuer:issuer,_ownerMasUser:"HUMAN"}],cursor:"c1",pollAfterMs:5000};
    if(name==="cloud_controller_room_cursors")return (args.p_input as {operation?:unknown})?.operation==="read"
      ? {profile:"atum.cloud-room-cursors/1",cursors:[{roomId:"!room:test",cursor:123}]}
      : {profile:"atum.cloud-room-cursors/1",saved:true};
    if(name==="matrix_agents_projection")return [{id:operation,principal:agent,agentPrincipal:agent,
      status:"active",roomId:"!assistant:test"}];
    if(name==="cloud_controller_access")return {profile:"atum.agent-access/1",state:"refused",effective:"none",
      reason:"trial_expired",episodeId:operation,startedAt:1000,stuckAt:301000,finalAt:2592001000,
      statusCode:"stuck",rotationAllowed:true,asOf:302000};
    if(name==="cloud_controller_file_operation")return {state:"revoked"};
    return true;
  };
  const googleCalls:Array<{controller:string;digest:string;input:unknown}>=[];
  const google=options.google?{controllerToken:async(controller:string,digest:string,input:unknown)=>{
    googleCalls.push({controller,digest,input});
    return {profile:"atum.google-connection/1",state:"active",accessToken:"ya29.synthetic-access-token-1234567890",
      expiresAt:Date.now()+60000,scopes:["openid","https://www.googleapis.com/auth/userinfo.email",
        "https://www.googleapis.com/auth/gmail.readonly","https://www.googleapis.com/auth/gmail.send",
        "https://www.googleapis.com/auth/calendar.calendarlist.readonly","https://www.googleapis.com/auth/calendar.events",
        "https://www.googleapis.com/auth/drive.readonly"],latchState:"latched",modelPolicy:"google_protected_only"};
  }}:undefined;
  const groupCalls:unknown[]=[];
  const group=options.group?async(call:unknown)=>{groupCalls.push(call);return {admitted:false,silent:true,reason:"encrypted_room",
    invocationId:"6f1d0a52-9a3c-4b7e-8d21-0c4e5f7a9b13",membershipReadAt:1000,decidedAt:1000,
    freshness:{source:"authoritative"}};}:undefined;
  return {calls,rpcCalls,sessions,googleCalls,groupCalls,handle:matrixCloudController({issuer},mas,rpc,()=>true,()=>true,{},
    undefined,undefined,undefined,google,undefined,undefined,undefined,group)};
}
test("controller rejects mixed/browser/malformed authority before touching MAS or SQL",async()=>{
  const invalidHeaders: Array<Record<string,string>>=[{origin:"https://evil.test"},{cookie:"x=y"},{"x-atum-principal":owner},
    {authorization:"c".repeat(43)},{authorization:"Bearer "+"c".repeat(44)},{"x-atum-controller":"1580000A-0000-4000-8000-000000000001"}];
  for(const headers of invalidHeaders) {
    const f=fixture();const response=await f.handle(request("lease",{executorId:executor,protocol:3,operation:"acquire"},headers),["lease"]);
    assert.equal(response.status,401);assert.deepEqual(f.calls,[]);assert.deepEqual(f.sessions,[]);
  }
});
test("cloud-group controller route preserves the frozen request body and derives its executor binding",async()=>{
  const f=fixture({group:true});
  const body={invocationId:"6f1d0a52-9a3c-4b7e-8d21-0c4e5f7a9b13",roomId:"!group:test",eventId:"$event",
    agentUserId:"@agent:test"};
  const response=await f.handle(request("group/claim",body),["executors",executor,"group","claim"]);
  assert.equal(response.status,200);
  assert.equal((await response.json() as {reason:string}).reason,"encrypted_room");
  assert.equal(f.groupCalls.length,1);
  assert.deepEqual((f.groupCalls[0] as {request:unknown}).request,body);
  assert.deepEqual(f.calls,["cloud_controller_mas_binding"]);
});
test("cloud-group controller route rejects a browser or wrong method before its group handler",async()=>{
  const f=fixture({group:true});
  const body={invocationId:"6f1d0a52-9a3c-4b7e-8d21-0c4e5f7a9b13",roomId:"!group:test",eventId:"$event",
    agentUserId:"@agent:test"};
  const browser=await f.handle(request("group/claim",body,{origin:"https://owner.test"}),["executors",executor,"group","claim"]);
  assert.equal(browser.status,401);
  const get=await f.handle(request("group/claim"),["executors",executor,"group","claim"]);
  assert.equal(get.status,400);
  assert.deepEqual(f.groupCalls,[]);
});
test("participant suspension refuses session before its one-shot create fence",async()=>{
  const f=fixture({inactive:true}); const r=await f.handle(request("session",{operation:"create"}),["executors",executor,"session"]);
  assert.equal(r.status,403);assert.deepEqual(f.calls,["cloud_controller_mas_binding","matrix_suspend_mas_participant"]);assert.deepEqual(f.sessions,[]);
});
test("known issuance failed finish is fenced and revoked without releasing its token",async()=>{
  const f=fixture({finish:false});const r=await f.handle(request("session",{operation:"create"}),["executors",executor,"session"]);
  assert.equal(r.status,503);assert.ok(f.calls.includes("cloud_controller_session_abandon"));assert.deepEqual(f.sessions,["create","revoke"]);
  assert.doesNotMatch(await r.text(),/private-access|SESSION/);
});
test("unknown issuance stays pending without another MAS create or invented compensation",async()=>{
  const f=fixture({unknown:true});const r=await f.handle(request("session",{operation:"create"}),["executors",executor,"session"]);
  assert.equal(r.status,503);assert.deepEqual(f.sessions,["create"]);assert.ok(!f.calls.includes("cloud_controller_session_finish"));
});
test("owner-reader issuance uses its human binding and has no agent participant",async()=>{
  const f=fixture({reader:true});const r=await f.handle(request("session",{operation:"create"}),["executors",executor,"session"]);
  assert.equal(r.status,200);assert.equal(f.sessions[0],"create");
  const body=await r.json();assert.deepEqual({...body,expiresAt:0},{executorId:executor,userId:"@canonical-human:test",deviceId:"COMPANION",accessToken:"private-access",expiresAt:0});
  assert.equal(typeof body.expiresAt,"number");
  const begin=f.rpcCalls.find(call=>call.name==="cloud_controller_session_begin");assert.equal(begin?.args.p_operation,"create");
});
test("reader authorization is exact GET, live-human guarded, and exposes no task capability",async()=>{
  const f=fixture({reader:true});const r=await f.handle(request("reader"),["executors",executor,"reader"]);
  assert.equal(r.status,200);const body=await r.json();assert.deepEqual({...body,validUntil:0},{executorId:executor,deviceId:"COMPANION",readAllowed:true,validUntil:0});assert.equal(typeof body.validUntil,"number");
  assert.deepEqual(f.calls,["cloud_controller_mas_binding","cloud_owner_reader_authorization"]);
  const blocked=fixture({reader:true});assert.equal((await blocked.handle(request("reader",{}),["executors",executor,"reader"])).status,400);
});
test("reader issuance refuses an over-hour session before finish while preserving the agent allowance",async()=>{
  const expiresAt=new Date(Date.now()+3603000).toISOString();
  const reader=fixture({reader:true,expiresAt});
  const refused=await reader.handle(request("session",{operation:"create"}),["executors",executor,"session"]);
  assert.equal(refused.status,503);assert.deepEqual(reader.sessions,["create","revoke"]);
  assert.ok(!reader.calls.includes("cloud_controller_session_finish"));
  assert.ok(reader.calls.includes("cloud_controller_session_abandon"));
  assert.doesNotMatch(await refused.text(),/private-access/);
  const agent=fixture({expiresAt});
  assert.equal((await agent.handle(request("session",{operation:"create"}),["executors",executor,"session"])).status,200);
});
test("unknown rotation withdraws the original known MAS session",async()=>{
  const f=fixture({action:"rotate",unknown:true});
  const r=await f.handle(request("session",{operation:"rotate"}),["executors",executor,"session"]);
  assert.equal(r.status,503);assert.deepEqual(f.sessions,["rotate","revoke"]);
  const abandon=f.rpcCalls.find(call=>call.name==="cloud_controller_session_abandon");
  assert.deepEqual({session:abandon?.args.p_session,expires:abandon?.args.p_expires},{session:"ORIGINAL",expires:null});
});
test("mismatched rotated session withdraws the original session before it can activate",async()=>{
  const f=fixture({action:"rotate",sessionId:"OTHER"});
  const r=await f.handle(request("session",{operation:"rotate"}),["executors",executor,"session"]);
  assert.equal(r.status,503);assert.deepEqual(f.sessions,["rotate","revoke"]);
  const abandon=f.rpcCalls.find(call=>call.name==="cloud_controller_session_abandon");
  assert.deepEqual({session:abandon?.args.p_session,expires:abandon?.args.p_expires},{session:"ORIGINAL",expires:null});
  assert.ok(!f.calls.includes("cloud_controller_session_finish"));
  assert.doesNotMatch(await r.text(),/private-access|ORIGINAL|OTHER/);
});
test("malformed rotated expiry withdraws its known session with a null expiry and never returns a token",async()=>{
  const f=fixture({action:"rotate",sessionId:"ORIGINAL",expiresAt:"not-a-date"});
  const r=await f.handle(request("session",{operation:"rotate"}),["executors",executor,"session"]);
  assert.equal(r.status,503);assert.deepEqual(f.sessions,["rotate","revoke"]);
  const abandon=f.rpcCalls.find(call=>call.name==="cloud_controller_session_abandon");
  assert.deepEqual({session:abandon?.args.p_session,expires:abandon?.args.p_expires},{session:"ORIGINAL",expires:null});
  assert.ok(!f.calls.includes("cloud_controller_session_finish"));
  assert.doesNotMatch(await r.text(),/private-access|ORIGINAL/);
});
test("identity accepts the exact empty POST body through the controller operation",async()=>{
  const f=fixture();const r=await f.handle(request("identity",{}),["executors",executor,"identity"]);
  assert.equal(r.status,200);assert.ok(f.calls.includes("cloud_controller_operation"));
});
test("assignments obtain actual owner Matrix ID and strip internal MAS bindings",async()=>{
  const f=fixture();const r=await f.handle(request("assignments"),["assignments"]);
  assert.equal(r.status,200);assert.deepEqual((await r.json()).assignments,[{executorId:executor,ownerUserId:"@canonical-human:test"}]);
});
test("the controller binds exactly one lifecycle room through its authenticated executor",async()=>{
  const f=fixture();
  const response=await f.handle(request("conversation",{roomId:"!assistant:test"}),
    ["executors",executor,"conversation"]);
  assert.equal(response.status,200);
  assert.deepEqual(f.calls,["cloud_controller_mas_binding","cloud_controller_agent_lifecycle_room"],
    "the room is proven direct before the bind RPC");
  const call=f.rpcCalls.find(entry=>entry.name==="cloud_controller_agent_lifecycle_room");
  assert.deepEqual(call?.args,{
    p_controller:controller,p_executor:executor,
    p_credential_digest:call?.args.p_credential_digest,p_room:"!assistant:test",
  });
  assert.equal(String(call?.args.p_credential_digest).length,64);
  for(const body of [{roomId:"assistant"},{roomId:"!assistant:test",owner},{roomId:1}]) {
    const invalid=fixture();
    assert.equal((await invalid.handle(request("conversation",body),
      ["executors",executor,"conversation"])).status,400);
    assert.deepEqual(invalid.calls,[]);
  }
});
test("the bind refuses a room that is not exactly the owner's and agent's direct conversation",async()=>{
  const third={...assistantRoomState("!assistant:test")};
  third.state=[...third.state,{type:"m.room.member",state_key:"@friend:test",sender:"@friend:test",content:{membership:"join"}}];
  for(const [label,state] of [
    ["group",third],
    ["missing agent",{state:assistantRoomState("!assistant:test").state.filter(event=>event.state_key!=="@agent:test")}],
    ["untyped",{state:assistantRoomState("!assistant:test").state.map(event=>
      event.type==="m.room.create"?{...event,content:{}}:event)}],
    ["invited agent",{state:assistantRoomState("!assistant:test").state.map(event=>
      event.state_key==="@agent:test"?{...event,content:{membership:"invite"}}:event)}],
    ["not found",null],
  ] as const) {
    const f=fixture({roomState:state});
    const response=await f.handle(request("conversation",{roomId:"!assistant:test"}),
      ["executors",executor,"conversation"]);
    assert.equal(response.status,409,label);
    assert.deepEqual(await response.json(),{error:"matrix_409",details:{reason:"room_mismatch"}},label);
    assert.deepEqual(f.calls,["cloud_controller_mas_binding"],`${label}: nothing is recorded`);
  }
});
test("the bind accepts the phone-created room while the owner is still on the agent's invitation",async()=>{
  const state=assistantRoomState("!assistant:test");
  state.state=state.state.map(event=>event.state_key==="@canonical-human:test"
    ?{...event,sender:"@agent:test",content:{membership:"invite"}}:event);
  const f=fixture({roomState:state});
  const response=await f.handle(request("conversation",{roomId:"!assistant:test"}),
    ["executors",executor,"conversation"]);
  assert.equal(response.status,200);
  assert.equal(f.rpcCalls.filter(call=>call.name==="cloud_controller_agent_lifecycle_room").length,1);

  const foreign=assistantRoomState("!assistant:test");
  foreign.state=foreign.state.map(event=>event.state_key==="@canonical-human:test"
    ?{...event,sender:"@friend:test",content:{membership:"invite"}}:event);
  const denied=fixture({roomState:foreign});
  const refused=await denied.handle(request("conversation",{roomId:"!assistant:test"}),
    ["executors",executor,"conversation"]);
  assert.equal(refused.status,409);
  assert.deepEqual(denied.calls,["cloud_controller_mas_binding"]);
});
test("the bind fails closed when the room verifier is unavailable or not configured",async()=>{
  const unavailable=fixture({roomStateFailure:true});
  const failed=await unavailable.handle(request("conversation",{roomId:"!assistant:test"}),
    ["executors",executor,"conversation"]);
  assert.equal(failed.status,503);
  assert.deepEqual(await failed.json(),{error:"matrix_503",details:{reason:"mas_unavailable"}});
  assert.deepEqual(unavailable.calls,["cloud_controller_mas_binding"]);

  const unconfigured=fixture({roomVerifier:false});
  const refused=await unconfigured.handle(request("conversation",{roomId:"!assistant:test"}),
    ["executors",executor,"conversation"]);
  assert.equal(refused.status,503);
  assert.deepEqual(await refused.json(),{error:"matrix_503",details:{reason:"not_configured"}});
  assert.deepEqual(unconfigured.calls,["cloud_controller_mas_binding"]);
});
test("the controller reads the platform canonical room without depending on MAS status",async()=>{
  const f=fixture();
  const response=await f.handle(request("conversation"),["executors",executor,"conversation"]);
  assert.equal(response.status,200);
  assert.deepEqual(await response.json(),{profile:"atum.controller-agent-conversation/1",roomId:"!assistant:test"});
  assert.deepEqual(f.calls,["cloud_controller_mas_binding","matrix_agents_projection"]);
  const binding=f.rpcCalls[0];
  assert.deepEqual(binding?.args,{p_controller:controller,p_executor:executor,
    p_credential_digest:binding?.args.p_credential_digest});
  assert.equal(String(binding?.args.p_credential_digest).length,64);
  assert.deepEqual(f.rpcCalls[1],{name:"matrix_agents_projection",args:{p_owner:owner}});
});
test("room cursors use the authenticated executor binding and accept only monotonic-safe shapes",async()=>{
  const read=fixture(), readInput={operation:"read",executorId:executor};
  const response=await read.handle(request("cursors",readInput),["cursors"]);
  assert.equal(response.status,200);
  assert.deepEqual(await response.json(),{profile:"atum.cloud-room-cursors/1",cursors:[{roomId:"!room:test",cursor:123}]});
  const rpc=read.rpcCalls.find(call=>call.name==="cloud_controller_room_cursors");
  assert.deepEqual(rpc?.args.p_input,readInput);assert.equal(rpc?.args.p_executor,executor);

  const write=fixture(), writeInput={operation:"write",executorId:executor,cursors:[{roomId:"!room:test",cursor:124}]};
  const written=await write.handle(request("cursors",writeInput),["cursors"]);
  assert.equal(written.status,200);assert.deepEqual(await written.json(),{profile:"atum.cloud-room-cursors/1",saved:true});

  for(const input of [{operation:"read",executorId:executor,cursors:[]},
    {operation:"write",executorId:executor,cursors:[{roomId:"!room:test",cursor:-1}]},
    {operation:"write",executorId:executor,cursors:[{roomId:"!room:test",cursor:1},{roomId:"!room:test",cursor:2}]}]) {
    const malformed=fixture();
    assert.equal((await malformed.handle(request("cursors",input),["cursors"])).status,400);
    assert.deepEqual(malformed.calls,[]);
  }
});
test("access tick derives authority from the controller executor and exposes bounded clocks",async()=>{
  const f=fixture();
  const input={profile:"atum.agent-access/1",operation:"tick",executorId:executor};
  const response=await f.handle(request("access",input),["access"]);
  assert.equal(response.status,200);
  const body=await response.json();
  assert.deepEqual(body,{profile:"atum.agent-access/1",state:"refused",effective:"none",
    reason:"trial_expired",episodeId:operation,startedAt:1000,stuckAt:301000,
    finalAt:2592001000,statusCode:"stuck",rotationAllowed:true,asOf:302000});
  assert.deepEqual(f.calls,["cloud_controller_mas_binding","cloud_controller_access"]);
  const call=f.rpcCalls.at(-1)!;
  assert.equal(call.args.p_controller,controller);assert.equal(call.args.p_executor,executor);
  assert.deepEqual(call.args.p_input,input);
});
test("access tick refuses caller-supplied authority before participant or SQL reads",async()=>{
  for(const input of [
    {profile:"atum.agent-access/1",operation:"tick",executorId:executor,ownerPrincipal:owner},
    {profile:"atum.agent-access/1",operation:"read",executorId:executor},
  ]) {
    const f=fixture();
    const response=await f.handle(request("access",input),["access"]);
    assert.equal(response.status,400);assert.deepEqual(f.calls,[]);
  }
});
test("Google token mint is controller-credential and live-participant bound",async()=>{
  const f=fixture({google:true});
  const input={profile:"atum.google-connection/1",operation:"mint",requestId:operation,
    executorId:executor,leaseToken:operation,invocationId:agent};
  const response=await f.handle(request("google-token",input),["google-token"]);
  assert.equal(response.status,200);
  const body=await response.json();
  assert.equal(body.latchState,"latched");assert.ok(!("refreshToken" in body) && !("refreshCiphertext" in body));
  assert.deepEqual(f.calls,["cloud_controller_mas_binding"]);
  assert.equal(f.googleCalls[0]?.controller,controller);
  assert.equal(f.googleCalls[0]?.digest.length,64);
  assert.deepEqual(f.googleCalls[0]?.input,input);
});
test("Google token mint refuses identity and credential fields before participant reads",async()=>{
  for(const input of [
    {profile:"atum.google-connection/1",operation:"mint",requestId:operation,executorId:executor,
      leaseToken:operation,invocationId:agent,ownerPrincipal:owner},
    {profile:"atum.google-connection/1",operation:"mint",requestId:operation,executorId:executor,
      leaseToken:operation,invocationId:agent,refreshToken:"private"},
  ]) {
    const f=fixture({google:true});
    const response=await f.handle(request("google-token",input),["google-token"]);
    assert.equal(response.status,400);assert.deepEqual(f.calls,[]);assert.deepEqual(f.googleCalls,[]);
  }
});
test("owner routes cannot be confused with execution or arbitrary enrollment actions",()=>{
  assert.equal(matrixCloudResource(["controller","assignments"]),null);
  assert.equal(matrixCloudResource(["enrollments",executor,"session"]),null);
  assert.deepEqual(matrixCloudResource(["enrollments",executor,"handoff"]),{kind:"cloud-enrollment",id:executor,action:"handoff"});
});

test("task-file operation uses authenticated controller and path executor after fresh participant checks",async()=>{
  const f=fixture(), input={operation:"read",grantId:operation,invocationId:agent};
  const response=await f.handle(request("files",input),["executors",executor,"files"]);
  assert.equal(response.status,200);
  assert.deepEqual(await response.json(),{state:"revoked"});
  assert.equal(response.headers.get("cache-control"),"no-store");
  assert.deepEqual(f.calls,["cloud_controller_mas_binding","cloud_controller_file_operation"]);
  const call=f.rpcCalls.at(-1)!;
  assert.equal(call.args.p_controller,controller);assert.equal(call.args.p_executor,executor);
  assert.deepEqual(call.args.p_input,input);
  assert.deepEqual(f.sessions,[]);
});

test("malformed task-file operations never reach participant or privileged storage authority",async()=>{
  const read={operation:"read",grantId:operation,invocationId:agent};
  const admit={...read,operation:"admit",artifactId:owner,sha256:"a".repeat(64),size:10};
  for(const input of [{...read,executorId:executor},{...read,operation:{toString:"read"}},
    {...read,grantId:null},{...admit,size:5242881},{...admit,sha256:"A".repeat(64)},
    {...read,operation:"finish",artifactId:owner,admissionId:agent,state:"committed",receipt:null}]) {
    const f=fixture();
    assert.equal((await f.handle(request("files",input),["executors",executor,"files"])).status,400);
    assert.deepEqual(f.calls,[]);assert.deepEqual(f.sessions,[]);
  }
  const f=fixture();
  assert.equal((await f.handle(request("files",{...read,executorId:executor}),["files"])).status,400);
  assert.deepEqual(f.calls,[]);
});

test("suspended task-file participants are withdrawn before private file authorization",async()=>{
  const f=fixture({inactive:true});
  const response=await f.handle(request("files",{operation:"read",grantId:operation,invocationId:agent}),["executors",executor,"files"]);
  assert.equal(response.status,403);
  assert.deepEqual(f.calls,["cloud_controller_mas_binding","matrix_suspend_mas_participant"]);
  assert.deepEqual(f.sessions,[]);
});
test("a busy dispatch answers 429 with Retry-After, so the controller waits; an unfunded one stays 403",async()=>{
  const mas:MasAuthority={introspect:async()=>null,agentUser:async()=>({id:"",matrixUser:""}),userStatus:async()=>"active",session:async()=>null};
  const dispatch={executorId:executor,protocol:3,operation:"dispatch",roomId:"!room:test",eventId:"$turn",requestHash:"a".repeat(64),
    senderDevice:"MAC",admission:"automatic",leaseToken:operation,invocationId:operation};
  for(const [reason,status,retryAfter] of [["busy",429,"15"],["budget_exhausted",403,null]] as const) {
    const calls:string[]=[];
    // The PostgREST adapter turns `raise exception 'matrix_denied' using detail=<reason>` into this error.
    const rpc=async(name:string)=>{
      calls.push(name);
      if(name==="cloud_controller_mas_binding")return binding;
      if(name==="cloud_controller_operation")throw cloudRpcError({code:"P0001",message:"matrix_denied",details:reason});
      throw new Error("unexpected authority operation");
    };
    const handle=matrixCloudController({issuer},mas,rpc,()=>true,()=>true,{env:{ATUM_STORE_CLOUD_DELIVERY:"true"}});
    const response=await handle(request("invocations",dispatch),["invocations"]);
    assert.equal(response.status,status);
    assert.equal(response.headers.get("retry-after"),retryAfter);
    assert.deepEqual(await response.json(),{error:`matrix_${status}`,details:{reason}});
    assert.deepEqual(calls,["cloud_controller_mas_binding","cloud_controller_operation"]);
  }
});

test("a funding denial committed by SQL (0236) answers exactly what the raised denial did",async()=>{
  const mas:MasAuthority={introspect:async()=>null,agentUser:async()=>({id:"",matrixUser:""}),userStatus:async()=>"active",session:async()=>null};
  const dispatch={executorId:executor,protocol:3,operation:"dispatch",roomId:"!room:test",eventId:"$turn",requestHash:"a".repeat(64),
    senderDevice:"MAC",admission:"automatic",leaseToken:operation,invocationId:operation};
  for(const reason of ["budget_exhausted","trial_expired","entitlement_required"]) {
    const answer=async(committed:boolean)=>{
      const rpc=async(name:string)=>{
        if(name==="cloud_controller_mas_binding")return binding;
        if(name==="cloud_controller_operation")
          return committed?{_cloudError:{status:403,reason}}:Promise.reject(cloudRpcError({code:"P0001",message:"matrix_denied",details:reason}));
        throw new Error("unexpected authority operation");
      };
      const response=await matrixCloudController({issuer},mas,rpc,()=>true,()=>true,{env:{ATUM_STORE_CLOUD_DELIVERY:"true"}})(request("invocations",dispatch),["invocations"]);
      return {status:response.status,retryAfter:response.headers.get("retry-after"),body:await response.json()};
    };
    const raised=await answer(false), committed=await answer(true);
    assert.deepEqual(committed,raised);
    assert.equal(committed.status,403);
    assert.deepEqual(committed.body,{error:"matrix_403",details:{reason}});
  }
});

test("a busy schedule dispatch answers 429 with Retry-After too, so the run waits instead of being dropped",async()=>{
  const mas:MasAuthority={introspect:async()=>null,agentUser:async()=>({id:"",matrixUser:""}),userStatus:async()=>"active",session:async()=>null};
  const dispatch={executorId:executor,protocol:3,operation:"dispatch",leaseToken:operation,occurrenceId:operation};
  const calls:string[]=[];
  const rpc=async(name:string)=>{
    calls.push(name);
    if(name==="cloud_controller_mas_binding")return binding;
    // 0215: `raise exception 'matrix_denied' using detail='busy'` from cloud_controller_occurrence, as the adapter reports it.
    if(name==="cloud_controller_occurrence")throw cloudRpcError({code:"P0001",message:"matrix_denied",details:"busy"});
    throw new Error("unexpected authority operation");
  };
  const handle=matrixCloudController({issuer},mas,rpc,()=>true,()=>true,{env:{ATUM_STORE_CLOUD_DELIVERY:"true"}});
  const response=await handle(request("occurrences",dispatch),["occurrences"]);
  assert.equal(response.status,429);
  assert.equal(response.headers.get("retry-after"),"15");
  assert.deepEqual(await response.json(),{error:"matrix_429",details:{reason:"busy"}});
  assert.deepEqual(calls,["cloud_controller_mas_binding","cloud_controller_occurrence"]);
});

test("a scheduled occurrence dispatch carries each 1.14 model source instead of becoming 503 internal",async()=>{
  const expiresAt=Date.now()+60_000;
  const dispatch={executorId:executor,protocol:3,operation:"dispatch",leaseToken:operation,occurrenceId:operation};
  const base={token:"A".repeat(43),expiresAt,aliases:["default"],ceilingMicroProtons:600,funding:"wallet",
    alias:"default",model:"nguyet-thuc",effort:"medium",policyDigest:"a".repeat(64),contextBudget:1_000_000,
    outputBudget:16_384,maxTurnMicroProtons:600};
  const variants=[
    ["atum",base],
    ["opencode_go",{token:"B".repeat(43),expiresAt,source:"opencode_go",aliases:["glm-5.2"],alias:"glm-5.2",model:"glm-5.2",
      effort:"high",policyDigest:"b".repeat(64),contextBudget:131_072,outputBudget:16_384,maxTurnMicroProtons:0,
      connectionRevision:2}],
    ["chatgpt_plan",{token:"C".repeat(43),expiresAt,source:"chatgpt_plan",aliases:["gpt-5.6-luna"],alias:"gpt-5.6-luna",
      model:"gpt-5.6-luna",effort:"medium",policyDigest:"c".repeat(64),contextBudget:196_608,
      outputBudget:16_384,maxTurnMicroProtons:0,relayRevision:3,relayDeviceServiceId:owner}],
  ] as const;
  for(const [source,model] of variants) {
    const answer={occurrenceId:operation,state:"dispatched",scheduleId:"ar_morning_brief",occurrenceAt:Date.now(),
      agentPrincipal:agent,executorId:executor,roomId:"!routine:test",expiresAt,grants:{model},
      budget:{reservationId:owner,funding:"wallet",ceilingMicroProtons:600,computeSeconds:60,firstAdmission:false}};
    const calls:string[]=[];
    const rpc=async(name:string)=>{
      calls.push(name);
      if(name==="cloud_controller_mas_binding")return binding;
      if(name==="cloud_controller_occurrence")return answer;
      throw new Error("unexpected authority operation");
    };
    const mas:MasAuthority={introspect:async()=>null,agentUser:async()=>({id:"",matrixUser:""}),userStatus:async()=>"active",session:async()=>null};
    const response=await matrixCloudController({issuer},mas,rpc,()=>true,()=>true,{env:{ATUM_STORE_CLOUD_DELIVERY:"true"}})(
      request("occurrences",dispatch),["occurrences"]);
    assert.equal(response.status,200,source);
    assert.deepEqual(await response.json(),answer,source);
    assert.deepEqual(calls,["cloud_controller_mas_binding","cloud_controller_occurrence"]);
  }
});

test("a malformed committed occurrence answer is a typed response_invalid refusal",async()=>{
  const dispatch={executorId:executor,protocol:3,operation:"dispatch",leaseToken:operation,occurrenceId:operation};
  const rpc=async(name:string)=>name==="cloud_controller_mas_binding"?binding:name==="cloud_controller_occurrence"
    ? {occurrenceId:operation,state:"dispatched",source:"atum",privateSql:"never disclose"}:undefined;
  const mas:MasAuthority={introspect:async()=>null,agentUser:async()=>({id:"",matrixUser:""}),userStatus:async()=>"active",session:async()=>null};
  const response=await matrixCloudController({issuer},mas,rpc,()=>true,()=>true,{env:{ATUM_STORE_CLOUD_DELIVERY:"true"}})(
    request("occurrences",dispatch),["occurrences"]);
  assert.equal(response.status,503);
  assert.deepEqual(await response.json(),{error:"matrix_503",details:{reason:"response_invalid"}});
});

test("the lease route admits the 0.20 controller's agentConversation readiness and refuses any other value before SQL",async()=>{
  const readiness={runtimeRevision:"b1f6a4fd68",capabilities:["browser","files","models","shell"],definitionRevision:7};
  const accepted=fixture();
  const body={operation:"acquire",executorId:executor,protocol:3,readiness:{...readiness,agentConversation:true}};
  const ok=await accepted.handle(request("lease",body),["lease"]);
  assert.equal(ok.status,200);
  const call=accepted.rpcCalls.find(entry=>entry.name==="cloud_controller_operation");
  assert.equal(call?.args.p_resource,"lease");assert.deepEqual(call?.args.p_input,body);
  for(const agentConversation of [false,"true",1,null]) {
    const f=fixture();
    const r=await f.handle(request("lease",{...body,readiness:{...readiness,agentConversation}}),["lease"]);
    assert.equal(r.status,400);assert.ok(!f.calls.includes("cloud_controller_operation"));
  }
});
test("the lease route passes only declared deploy or migration release reasons to SQL",async()=>{
  for(const reason of ["deploy","migration"] as const) {
    const f=fixture(),body={operation:"release",executorId:executor,protocol:3,leaseToken:operation,reason};
    const response=await f.handle(request("lease",body),["lease"]);
    assert.equal(response.status,200);
    const call=f.rpcCalls.find(entry=>entry.name==="cloud_controller_operation");
    assert.deepEqual(call?.args.p_input,body);
  }
  for(const reason of ["crash","",null]) {
    const f=fixture();
    const response=await f.handle(request("lease",{operation:"release",executorId:executor,protocol:3,leaseToken:operation,reason}),["lease"]);
    assert.equal(response.status,400);assert.ok(!f.calls.includes("cloud_controller_operation"));
  }
});

// Reliability R6: a custody refusal names its closed reason, once, with only the route in the log.
import {unavailable, type MatrixDiagnosticEvent} from "./matrix-authority.ts";
function closedFixture(options:{mas?:Partial<MasAuthority>;rpc?:(name:string)=>unknown;path?:string[];body?:unknown}={}) {
  const lines:Array<{event:MatrixDiagnosticEvent;fields:Record<string,string|boolean|number>}>=[];
  const mas:MasAuthority={introspect:async()=>null,agentUser:async()=>({id:"",matrixUser:""}),userMatrixId:async()=>"@h:test",
    userStatus:async()=>"active",session:async()=>null,...options.mas};
  const rpc=async(name:string)=>{
    const answer=options.rpc?.(name);
    if(answer!==undefined)return answer;
    if(name==="cloud_controller_mas_binding")return binding;
    throw Error("unexpected rpc "+name);
  };
  const handle=matrixCloudController({issuer},mas,rpc,()=>true,undefined,undefined,undefined,undefined,undefined,
    (event,fields)=>{lines.push({event,fields});});
  return {lines,call:()=>handle(request(options.path?.join("/")??"lease",options.body??{executorId:executor,protocol:3,operation:"acquire"}),options.path??["lease"])};
}
test("a custody 503 from MAS names mas_unavailable and logs one line with the route only",async()=>{
  const f=closedFixture({mas:{userStatus:async()=>{throw unavailable("mas_unavailable");}}});
  const r=await f.call();
  assert.equal(r.status,503);assert.deepEqual(await r.json(),{error:"matrix_503",details:{reason:"mas_unavailable"}});
  assert.equal(f.lines.length,1);assert.equal(f.lines[0]!.event,"atum_matrix_503");
  assert.deepEqual({...f.lines[0]!.fields,ms:0},{route:"controller/lease",reason:"mas_unavailable",ms:0});
  assert.ok(Number.isFinite(f.lines[0]!.fields.ms)&&Number(f.lines[0]!.fields.ms)>=0);
  assert.doesNotMatch(JSON.stringify(f.lines),/c{43}|HUMAN|AGENT|15800000/);
});
test("a custody binding of the wrong shape, or MAS reporting an unusable status, names binding_invalid",async()=>{
  const wrong=closedFixture({rpc:name=>name==="cloud_controller_mas_binding"?{...binding,issuer:"https://other.test/"}:undefined});
  const r=await wrong.call();
  assert.equal(r.status,503);assert.deepEqual(await r.json(),{error:"matrix_503",details:{reason:"binding_invalid"}});
  assert.equal(wrong.lines[0]!.fields.reason,"binding_invalid");
  const odd=closedFixture({mas:{userStatus:async()=>"unknown" as never}});
  assert.deepEqual(await (await odd.call()).json(),{error:"matrix_503",details:{reason:"binding_invalid"}});
});
test("a custody database failure names store_unavailable; an unclassified throw is internal, never bare",async()=>{
  const down=closedFixture({rpc:name=>{if(name==="cloud_controller_mas_binding")throw unavailable("store_unavailable");return undefined;}});
  assert.deepEqual(await (await down.call()).json(),{error:"matrix_503",details:{reason:"store_unavailable"}});
  const odd=closedFixture({rpc:name=>{if(name==="cloud_controller_mas_binding")throw Error("private SQL text");return undefined;}});
  const r=await odd.call();
  assert.equal(r.status,503);assert.deepEqual(await r.json(),{error:"matrix_503",details:{reason:"internal"}});
  assert.doesNotMatch(JSON.stringify(odd.lines),/private SQL/);
});
test("a custody refusal that is not a 503 writes no 503 line",async()=>{
  const locked=closedFixture({mas:{userStatus:async()=>"locked"},rpc:name=>name==="matrix_suspend_mas_participant"?true:undefined});
  assert.equal((await locked.call()).status,403);assert.deepEqual(locked.lines,[]);
});
test("the log line names the executor route's shape, not its executor",async()=>{
  const f=closedFixture({mas:{userStatus:async()=>{throw unavailable("mas_unavailable");}},path:["executors",executor,"session"],
    body:{operation:"create"}});
  assert.equal((await f.call()).status,503);
  assert.equal(f.lines[0]!.fields.route,"controller/executors/:id/session");
  assert.doesNotMatch(JSON.stringify(f.lines),/15800000/);
});
test("the definition route's own 503s name a closed reason and leave exactly one line (R6 review)",async()=>{
  for(const [name,mas,reason] of [
    ["MAS outage",{userStatus:async()=>{throw unavailable("mas_unavailable");}},"mas_unavailable"],
    ["participant status unknown",{userStatus:async()=>"unknown" as never},"binding_invalid"],
    ["unclassified failure",{userStatus:async()=>{throw Error("private provider text");}},"internal"],
  ] as const) {
    const f=closedFixture({mas});
    const path=["executors",executor,"definition"];
    const handle=matrixCloudController({issuer},{introspect:async()=>null,agentUser:async()=>({id:"",matrixUser:""}),
      userMatrixId:async()=>"@h:test",session:async()=>null,...mas},
      async(rpcName:string)=>{if(rpcName==="cloud_controller_mas_binding")return {...binding,kind:"cloud"};throw Error("unexpected rpc "+rpcName);},()=>true,undefined,undefined,undefined,undefined,undefined,
      (event,fields)=>{f.lines.push({event,fields});});
    const r=await handle(request(path.join("/"),undefined),path);
    assert.equal(r.status,503,name);assert.deepEqual(await r.json(),{error:"matrix_503",details:{reason}},name);
    assert.equal(f.lines.length,1,name);assert.equal(f.lines[0]!.event,"atum_matrix_503");
    assert.deepEqual({...f.lines[0]!.fields,ms:0},{route:"controller/executors/:id/definition",reason,ms:0},name);
    assert.doesNotMatch(JSON.stringify(f.lines),/15800000|private provider/,name);
  }
});

test('subscription fallback uses controller and participant authority with one exact closed request', async () => {
  const body={executorId:executor,invocationId:operation,leaseToken:operation,token:'t'.repeat(43),reason:'subscription_timeout'};
  const f=fixture();
  const answer=await f.handle(request('model-fallback',body),['model-fallback']);
  assert.equal(answer.status,200);
  assert.deepEqual(f.calls,['cloud_controller_mas_binding','cloud_controller_model_fallback']);
  assert.deepEqual(f.rpcCalls.at(-1)?.args.p_input,body);
  for(const change of [{reason:'invented'},{token:'short'},{leaseToken:'bad'},{unexpected:true}]) {
    const bad=fixture();
    assert.equal((await bad.handle(request('model-fallback',{...body,...change}),['model-fallback'])).status,400);
    assert.deepEqual(bad.calls,[]);
  }
  const reader=fixture({reader:true});
  assert.equal((await reader.handle(request('model-fallback',body),['model-fallback'])).status,403);
  assert.ok(!reader.calls.includes('cloud_controller_model_fallback'));
});
