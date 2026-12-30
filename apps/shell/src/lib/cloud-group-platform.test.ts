import { test } from "node:test";
import assert from "node:assert/strict";
import { cloudGroupPlatform } from "./cloud-group-platform.ts";

const controller="28500000-0000-4000-8000-000000000010";
const executor="28500000-0000-4000-8000-000000000011";
const owner="28500000-0000-4000-8000-000000000012";
const agent="28500000-0000-4000-8000-000000000013";
const invocation="28500000-0000-4000-8000-000000000014";
const ownerUser="@owner:test";
const agentUser="@agent:test";
const room="!group:test";
const event="$event";
const capabilities={memoryRead:true,memoryWrite:true,files:true,terminal:true,code:true,web:true,browser:true,
  google:true,devices:true,sessionSearch:true,ownerChats:true,skills:true,cron:true,mcp:true,messaging:true,delegation:true};

const json=(value:unknown,status=200)=>new Response(JSON.stringify(value),{status,headers:{"content-type":"application/json"}});

test("cloud-group claim uses one stream position plus current state and sends only verified facts to SQL",async()=>{
  const fetches:string[]=[];
  const fetch:typeof globalThis.fetch=async(input,init)=>{
    const url=new URL(typeof input==="string"?input:input instanceof URL?input:input.url);
    fetches.push(url.pathname);
    assert.equal(init?.method,"GET");
    assert.equal(new Headers(init?.headers).get("authorization"),"Bearer owner-token");
    if(url.pathname.endsWith("/sync"))return json({next_batch:"s100_1",rooms:{join:{[room]:{state:{events:[]}}}}});
    if(url.pathname.endsWith("/state"))return json([
      {type:"m.room.member",event_id:"$owner-member",state_key:ownerUser,origin_server_ts:900,content:{membership:"join"}},
      {type:"m.room.member",event_id:"$agent-member",state_key:agentUser,origin_server_ts:901,content:{membership:"join"}},
    ]);
    if(url.pathname.includes("/event/"))return json({type:"m.room.message",event_id:event,sender:ownerUser,
      content:{msgtype:"m.text",body:"hello","m.mentions":{user_ids:[agentUser]}}});
    return json({errcode:"M_NOT_FOUND"},404);
  };
  const calls:Array<{name:string;args:Record<string,unknown>}>=[];
  const rpc=async(name:string,args:Record<string,unknown>)=>{
    calls.push({name,args});
    if(name==="chat_view_begin")return {action:"create",operationId:"28500000-0000-4000-8000-000000000015",
      deviceId:"ATUMCV0123456789ABCDEF",sessionId:null};
    if(name==="chat_view_finish")return true;
    if(name==="cloud_group_audience_observe")return {audienceEpoch:0,freshness:{source:"projected",observedStreamPosition:100,factsStreamPosition:100}};
    if(name==="cloud_group_epoch_read")return {audienceEpoch:0,observedStreamToken:null};
    if(name==="cloud_group_classify")return {ownerPrincipal:owner,agentPrincipal:agent,usualCapabilities:capabilities,
      users:[{userId:ownerUser,kind:"owner"},{userId:agentUser,kind:"owner_agent"}]};
    if(name==="cloud_group_claim"){
      const facts=args.p_facts as Record<string,unknown>;
      assert.deepEqual(facts,{roomId:room,eventId:event,agentUserId:agentUser,encrypted:false,agentMembership:"join",
        ownerMembership:"join",freshness:{source:"authoritative"},senderKind:"owner",senderVerified:true,
        eventKind:"text",mentionsAgent:true,mentionsOtherOwnAgent:false,mentionsRoom:false,replyTarget:"none",
        eventAlreadyInvoked:false,members:[],audienceComplete:true,audienceEpoch:0});
      return {admitted:true,addressedBy:"mention",profile:"full",flags:{shared_room:false,reply_only:false,pet_surface:false},
        capabilities,claimEpoch:0,invocationId:invocation,membershipReadAt:1000,decidedAt:1000,
        freshness:{source:"authoritative"}};
    }
    throw new Error(`unexpected rpc ${name}`);
  };
  const gate=cloudGroupPlatform({rpc,homeserverUrl:()=>"https://matrix.test/",fetch,now:()=>1000,mas:{
    userMatrixId:async()=>ownerUser,
    session:async(action)=>action==="revoke"?null:{data:{id:"OwnerSession",attributes:{access_token:"owner-token",
      expires_at:new Date(3_601_000).toISOString()}}},
  }});
  const response=await gate({operation:"claim",controller,digest:"c".repeat(64),executor,
    binding:{kind:"cloud",issuer:"https://issuer.test/",ownerMasUser:"OWNER",ownerPrincipal:owner,
      agentPrincipal:agent,userId:agentUser},request:{invocationId:invocation,roomId:room,eventId:event,agentUserId:agentUser}});
  assert.equal((response as {profile:string}).profile,"full");
  assert.equal(fetches.filter(path=>path.endsWith("/sync")).length,1,"one stream-position read");
  assert.equal(fetches.filter(path=>path.endsWith("/state")).length,1,"one authoritative current-state read");
  assert.equal(fetches.filter(path=>path.endsWith("/messages")).length,0,"no bounded history window");
  assert.equal(calls.filter(call=>call.name==="cloud_group_audience_observe").length,1);
  assert.equal(calls.filter(call=>call.name==="cloud_group_claim").length,1);
});

test("current state drives the profile without forwarding display metadata",async()=>{
  const guest="@guest:test";let observed:unknown;
  const rpc=async(name:string,args:Record<string,unknown>)=>{
    if(name==="chat_view_begin")return {action:"create",operationId:"28500000-0000-4000-8000-000000000015",
      deviceId:"ATUMCV0123456789ABCDEF",sessionId:null};
    if(name==="chat_view_finish")return true;
    if(name==="cloud_group_epoch_read")return {audienceEpoch:7,observedStreamToken:"s99_1"};
    if(name==="cloud_group_audience_observe"){observed=args.p_events;return {audienceEpoch:7};}
    if(name==="cloud_group_classify")return {ownerPrincipal:owner,agentPrincipal:agent,usualCapabilities:capabilities,
      users:[{userId:ownerUser,kind:"owner"},{userId:agentUser,kind:"owner_agent"},{userId:guest,kind:"human"}]};
    if(name==="cloud_group_claim"){
      const facts=args.p_facts as {members:unknown;audienceComplete:boolean;audienceEpoch:number};
      assert.deepEqual(facts.members,[{userId:guest,membership:"join",kind:"human"}]);
      assert.equal(facts.audienceComplete,true);assert.equal(facts.audienceEpoch,7);
      return {admitted:true,addressedBy:"mention",profile:"reply_only",
        flags:{shared_room:true,reply_only:true,pet_surface:false},capabilities:Object.fromEntries(Object.keys(capabilities).map(key=>[key,false])),
        claimEpoch:7,invocationId:invocation,membershipReadAt:1000,decidedAt:1000,freshness:{source:"authoritative"}};
    }
    throw new Error(`unexpected rpc ${name}`);
  };
  const fetch:typeof globalThis.fetch=async(input)=>{
    const url=new URL(typeof input==="string"?input:input instanceof URL?input:input.url);
    if(url.pathname.endsWith("/sync"))return json({next_batch:"s100_1",rooms:{join:{[room]:{timeline:{events:[]}}}}});
    if(url.pathname.endsWith("/state"))return json([
      {type:"m.room.member",event_id:"$owner-member",state_key:ownerUser,content:{membership:"join"}},
      {type:"m.room.member",event_id:"$agent-member",state_key:agentUser,content:{membership:"join"}},
      {type:"m.room.member",event_id:"$guest-profile",state_key:guest,content:{membership:"join",displayname:"New"},
        unsigned:{prev_content:{membership:"join",displayname:"Old"}}},
    ]);
    if(url.pathname.includes("/event/"))return json({type:"m.room.message",event_id:event,sender:ownerUser,
      content:{msgtype:"m.text","m.mentions":{user_ids:[agentUser]}}});
    return json({},404);
  };
  const gate=cloudGroupPlatform({rpc,homeserverUrl:()=>"https://matrix.test/",fetch,now:()=>1000,mas:{
    userMatrixId:async()=>ownerUser,session:async()=>({data:{id:"OwnerSession",attributes:{access_token:"owner-token",
      expires_at:new Date(3_601_000).toISOString()}}}),
  }});
  await gate({operation:"claim",controller,digest:"c".repeat(64),executor,binding:{kind:"cloud",issuer:"https://issuer.test/",
    ownerMasUser:"OWNER",ownerPrincipal:owner,agentPrincipal:agent,userId:agentUser},
    request:{invocationId:invocation,roomId:room,eventId:event,agentUserId:agentUser}});
  assert.deepEqual((observed as Array<Record<string,unknown>>).find(item=>item.userId===guest),
    {eventId:"$guest-profile",userId:guest,membership:"join",streamPosition:100});
});

test("a Synapse fence read failure records and returns the atomic membership_unknown halt",async()=>{
  const calls:string[]=[];
  const rpc=async(name:string)=>{calls.push(name);
    if(name==="chat_view_begin")return {action:"create",operationId:"28500000-0000-4000-8000-000000000015",
      deviceId:"ATUMCV0123456789ABCDEF",sessionId:null};
    if(name==="chat_view_finish")return true;
    if(name==="cloud_group_epoch_read")return {audienceEpoch:4,observedStreamToken:"s100_1"};
    if(name==="cloud_group_membership_unknown")return {verdict:"halt",reason:"membership_unknown",rerun:"reply_only",
      invocationId:invocation,claimEpoch:4,audienceEpoch:4,decidedAt:1000,
      freshness:{source:"projected",observedStreamPosition:null,factsStreamPosition:null}};
    throw new Error(`unexpected rpc ${name}`);
  };
  const gate=cloudGroupPlatform({rpc,homeserverUrl:()=>"https://matrix.test/",fetch:async()=>{throw Error("offline");},now:()=>1000,
    mas:{userMatrixId:async()=>ownerUser,session:async()=>({data:{id:"OwnerSession",attributes:{access_token:"owner-token",
      expires_at:new Date(3_601_000).toISOString()}}})}});
  const result=await gate({operation:"fence",controller,digest:"c".repeat(64),executor,
    binding:{kind:"cloud",issuer:"https://issuer.test/",ownerMasUser:"OWNER",ownerPrincipal:owner,
      agentPrincipal:agent,userId:agentUser},request:{invocationId:invocation,roomId:room,eventId:event,
      agentUserId:agentUser,effect:"files"}}) as {reason:string};
  assert.equal(result.reason,"membership_unknown");
  assert.equal(calls.filter(name=>name==="cloud_group_membership_unknown").length,1);
});

test("current-state membership is bounded at 500 and overflow fails closed",async()=>{
  const state=[
    {type:"m.room.member",event_id:"$owner-member",state_key:ownerUser,content:{membership:"join"}},
    {type:"m.room.member",event_id:"$agent-member",state_key:agentUser,content:{membership:"join"}},
    ...Array.from({length:499},(_,index)=>({type:"m.room.member",event_id:`$guest-${index}`,
      state_key:`@guest-${index}:test`,content:{membership:"leave"}})),
  ];
  const rpc=async(name:string,args:Record<string,unknown>)=>{
    if(name==="chat_view_begin")return {action:"create",operationId:"28500000-0000-4000-8000-000000000015",
      deviceId:"ATUMCV0123456789ABCDEF",sessionId:null};
    if(name==="chat_view_finish")return true;
    if(name==="cloud_group_epoch_read")return {audienceEpoch:0,observedStreamToken:null};
    if(name==="cloud_group_audience_observe"){
      assert.equal((args.p_events as unknown[]).length,500);return {audienceEpoch:0};
    }
    if(name==="cloud_group_classify")return {ownerPrincipal:owner,agentPrincipal:agent,usualCapabilities:capabilities,
      users:(args.p_users as string[]).map(userId=>({userId,kind:userId===ownerUser?"owner":userId===agentUser?"owner_agent":"human"}))};
    if(name==="cloud_group_claim"){
      const facts=args.p_facts as {members:unknown[];audienceComplete:boolean;freshness:unknown};
      assert.equal(facts.members.length,100);assert.equal(facts.audienceComplete,false);
      assert.deepEqual(facts.freshness,{source:"projected",observedStreamPosition:null,factsStreamPosition:null});
      return {admitted:true,addressedBy:"mention",profile:"reply_only",
        flags:{shared_room:true,reply_only:true,pet_surface:false},capabilities:Object.fromEntries(Object.keys(capabilities).map(key=>[key,false])),
        claimEpoch:0,invocationId:invocation,membershipReadAt:1000,decidedAt:1000,
        freshness:{source:"projected",observedStreamPosition:null,factsStreamPosition:null}};
    }
    throw new Error(`unexpected rpc ${name}`);
  };
  const fetch:typeof globalThis.fetch=async(input)=>{
    const url=new URL(typeof input==="string"?input:input instanceof URL?input:input.url);
    if(url.pathname.endsWith("/sync"))return json({next_batch:"s100_1",rooms:{join:{[room]:{timeline:{events:[]}}}}});
    if(url.pathname.endsWith("/state"))return json(state);
    if(url.pathname.includes("/event/"))return json({type:"m.room.message",event_id:event,sender:ownerUser,
      content:{msgtype:"m.text","m.mentions":{user_ids:[agentUser]}}});
    return json({},404);
  };
  const gate=cloudGroupPlatform({rpc,homeserverUrl:()=>"https://matrix.test/",fetch,now:()=>1000,mas:{
    userMatrixId:async()=>ownerUser,session:async()=>({data:{id:"OwnerSession",attributes:{access_token:"owner-token",
      expires_at:new Date(3_601_000).toISOString()}}}),
  }});
  const result=await gate({operation:"claim",controller,digest:"c".repeat(64),executor,
    binding:{kind:"cloud",issuer:"https://issuer.test/",ownerMasUser:"OWNER",ownerPrincipal:owner,
      agentPrincipal:agent,userId:agentUser},request:{invocationId:invocation,roomId:room,eventId:event,
      agentUserId:agentUser}}) as {profile:string};
  assert.equal(result.profile,"reply_only");
});

test("controller-supplied membership, profile or freshness fields are rejected before Synapse or SQL",async()=>{
  let touched=false;
  const gate=cloudGroupPlatform({rpc:async()=>{touched=true;return null;},homeserverUrl:()=>"https://matrix.test/",
    fetch:async()=>{touched=true;return json({});},mas:{userMatrixId:async()=>ownerUser,session:async()=>null}});
  await assert.rejects(()=>gate({operation:"claim",controller,digest:"c".repeat(64),executor,
    binding:{kind:"cloud",issuer:"https://issuer.test/",ownerMasUser:"OWNER",ownerPrincipal:owner,
      agentPrincipal:agent,userId:agentUser},request:{invocationId:invocation,roomId:room,eventId:event,
      agentUserId:agentUser,profile:"full"}}),/invalid/u);
  assert.equal(touched,false);
});
