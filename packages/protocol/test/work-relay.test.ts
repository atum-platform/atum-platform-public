import { readFileSync } from "node:fs";
import { expect, it } from "vitest";
import { WorkRelaySubscriptionReportSchema, WorkRelaySubscriptionReportReplySchema, WorkRelayResetArgumentsSchema, WorkRelayResetReceiptSchema, WorkRelayToolsCallRequestSchema, WorkRelaySendArgumentsSchema, WorkRelayScheduledArgumentsSchema, WorkRelayResetSchema, WorkRelaySelectionSchema, WorkRelayReceiptSchema, workRelayFallbackAllowed } from "../src/work-relay.js";
import { AccountPlanFactReportSchema, AccountPlanFactReportReplySchema, WorkLaunchArguments12Schema } from "../src/work-route.js";
const request_id="relay_request_0000000001";
const envelope={request_id,event_id:"$owner1",room_id:"!dm:example.test",selection_rev:1};
const gateId={deviceServiceId:"d1b1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d",accountId:"d2b1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d",routeEpoch:1};
it("accepts IDs only and rejects instruction/target overrides",()=>{
 expect(WorkRelaySendArgumentsSchema.parse(envelope)).toEqual(envelope);
 for(const key of ["text","history","plan","model","mode","threadId","prompt","permit","job_id","occurrence_id"]) expect(WorkRelaySendArgumentsSchema.safeParse({...envelope,[key]:"override"}).success,key).toBe(false);
 for(const bad of [0,-1,1.5,Number.MAX_SAFE_INTEGER+1]) expect(WorkRelaySendArgumentsSchema.safeParse({...envelope,selection_rev:bad}).success).toBe(false);
});
it("keeps reserved providers separate from legacy launch",()=>{
 expect(WorkRelaySelectionSchema.safeParse({provider:"atum-work",plan:"claude",model:"opus",revision:1}).success).toBe(true);
 expect(WorkLaunchArguments12Schema.safeParse({requestId:request_id,projectId:"p",task:"hello",ownerEvent:"$owner1",notAfter:1,plan:"claude"}).success).toBe(false);
});
it("requires a history boundary for noninitial reset",()=>{
 expect(WorkRelayResetSchema.parse({epoch:0,historyFloor:null}).epoch).toBe(0);
 expect(WorkRelayResetSchema.safeParse({epoch:1,historyFloor:null}).success).toBe(false);
 expect(WorkRelayResetSchema.safeParse({epoch:0,historyFloor:"$old"}).success).toBe(false);
});
it("only durable non-dispatch allows fallback",()=>{
 const refused=WorkRelayReceiptSchema.parse({gateId,requestId:request_id,class:"refused",receipt:"refused",forwarded:false,reason:"changed"});
 expect(workRelayFallbackAllowed(refused)).toBe(true);
 for(const receipt of [{class:"none",receipt:"none"},{class:"ambiguous",receipt:"admitted",forwarded:false,reason:"session_replaced"},{class:"terminal",receipt:"failed",finishedAt:1,stopConfirmed:false},{class:"revoked",receipt:"revoked",stopConfirmed:false}]) expect(workRelayFallbackAllowed(WorkRelayReceiptSchema.parse({gateId,requestId:request_id,...receipt}))).toBe(false);
 expect(WorkRelayReceiptSchema.safeParse({...refused,forwarded:true}).success).toBe(false);
});
it("checks pack fixtures against executable reader",()=>{
 const base=new URL("../../../spec/work-route/v1.3/",import.meta.url);
 const pack=JSON.parse(readFileSync(new URL("contract.json",base),"utf8"));
 for(const f of pack.fixtures.filter((f:{message:string})=>f.message==="work.relay.send")) expect(WorkRelaySendArgumentsSchema.safeParse(JSON.parse(readFileSync(new URL(f.file,base),"utf8"))).success).toBe(f.expect==="accept");
});
it("admits a strict scheduled envelope under a standing permit",()=>{
 const scheduled={request_id,job_id:"brief",occurrence_id:"due:1",scheduled_at:1000,job_name:"Brief",selection_rev:1,permit:{agentPrincipal:gateId.accountId,deviceServiceId:gateId.deviceServiceId,plan:"codex",consentRevision:1,alsoWhenScheduled:true},prompt:"Write the brief"};
 expect(WorkRelayScheduledArgumentsSchema.safeParse(scheduled).success).toBe(true);
 expect(WorkRelaySendArgumentsSchema.safeParse(scheduled).success).toBe(true);
 expect(WorkRelayToolsCallRequestSchema.safeParse({jsonrpc:"2.0",id:1,method:"tools/call",params:{name:"send",arguments:scheduled}}).success).toBe(true);
 for (const extra of [{room_id:envelope.room_id},{model:"override"},{event_id:"$forged"}]) expect(WorkRelaySendArgumentsSchema.safeParse({...scheduled,...extra}).success).toBe(false);
 expect(WorkRelayScheduledArgumentsSchema.safeParse({...scheduled,permit:{...scheduled.permit,alsoWhenScheduled:false}}).success).toBe(false);
});
it("close has a distinct terminal receipt, never permits inference fallback",()=>{
 const closed=WorkRelayReceiptSchema.parse({gateId,requestId:request_id,class:"closed",receipt:"closed"});
 expect(workRelayFallbackAllowed(closed)).toBe(false);
 expect(WorkRelayReceiptSchema.safeParse({...closed,answer:"extra"}).success).toBe(false);
});
it("pins closed, frozen-answer and explicit-null status fixtures",async()=>{
 const {WorkRelayStatusSchema}=await import("../src/work-relay.js");
 const read=(name:string)=>JSON.parse(readFileSync(new URL(`../../../spec/work-route/v1.3/fixtures/relay/${name}.json`,import.meta.url),"utf8"));
 expect(WorkRelayReceiptSchema.safeParse(read("receipt-closed")).success).toBe(true);
 expect(WorkRelayReceiptSchema.safeParse(read("receipt-answered")).success).toBe(true);
 const status=read("status-empty");
 expect(WorkRelayStatusSchema.safeParse(status).success).toBe(true);
 delete status.openOperation;
 expect(WorkRelayStatusSchema.safeParse(status).success).toBe(false);
});
it("adds relay overloads while accepting inherited tool calls",async()=>{
 const {WorkRelayToolsCallRequestSchema}=await import("../src/work-relay.js");
 const call=(name:string,args:unknown)=>({jsonrpc:"2.0",id:1,method:"tools/call",params:{name,arguments:args}});
 for(const args of [{request_id},{threadId:"thread:1"}]) expect(WorkRelayToolsCallRequestSchema.safeParse(call("read",args)).success).toBe(true);
 expect(WorkRelayToolsCallRequestSchema.safeParse(call("close",{request_id})).success).toBe(true);
 expect(WorkRelayToolsCallRequestSchema.safeParse(call("send",{...envelope,text:"forged"})).success).toBe(false);
});

it("reset is room-scoped, strict, and never permits fallback",()=>{
 const call=(args:unknown)=>({jsonrpc:"2.0",id:1,method:"tools/call",params:{name:"reset",arguments:args}});
 const args={room_id:envelope.room_id,request_id};
 expect(WorkRelayToolsCallRequestSchema.safeParse(call(args)).success).toBe(true);
 expect(WorkRelayToolsCallRequestSchema.safeParse(call({...args,floor_event_id:"$reset"})).success).toBe(true);
 for(const floor_event_id of ["", "invalid", 4, null]) expect(WorkRelayResetArgumentsSchema.safeParse({...args,floor_event_id}).success).toBe(false);
 for(const invalid of [{request_id},{...args,text:"override"},{...args,room_id:"foreign"},{...args,request_id:"bad+/request"}]) {
  expect(WorkRelayResetArgumentsSchema.safeParse(invalid).success).toBe(false);
  expect(WorkRelayToolsCallRequestSchema.safeParse(call(invalid)).success).toBe(false);
 }
 for(const stopConfirmed of [false,true]) {
  const receipt=WorkRelayReceiptSchema.parse({gateId,requestId:request_id,class:"reset",receipt:"reset",epoch:1,stopConfirmed});
  expect(workRelayFallbackAllowed(receipt)).toBe(false);
 }
 for(const epoch of [0,-1,1.5,Number.MAX_SAFE_INTEGER+1]) expect(WorkRelayResetReceiptSchema.safeParse({gateId,requestId:request_id,class:"reset",receipt:"reset",epoch,stopConfirmed:true}).success).toBe(false);
});
it("reset pack fixtures agree with executable request and receipt readers",()=>{
 const base=new URL("../../../spec/work-route/v1.3/",import.meta.url);
 const pack=JSON.parse(readFileSync(new URL("contract.json",base),"utf8"));
 for(const f of pack.fixtures) {
  const schema=f.message==="work.relay.reset"?WorkRelayResetArgumentsSchema:f.message==="work.relay.reset.result"?WorkRelayResetReceiptSchema:undefined;
  if(schema) expect(schema.safeParse(JSON.parse(readFileSync(new URL(f.file,base),"utf8"))).success,f.file).toBe(f.expect==="accept");
 }
});

it("accepts only an event-bound response to a native question", async () => {
 const { WorkRelayQuestionResultSchema } = await import("../src/work-relay.js");
 const call=(args:unknown)=>({jsonrpc:"2.0",id:1,method:"tools/call",params:{name:"question",arguments:args}});
 const response={request_id,action:"respond",question_id:"native:question:1",question_event_id:"$question",event_id:"$reply"};
 expect(WorkRelayToolsCallRequestSchema.safeParse(call({request_id,action:"read"})).success).toBe(true);
 expect(WorkRelayToolsCallRequestSchema.safeParse(call(response)).success).toBe(true);
 for(const invalid of [{...response,answers:{q:"blue"}},{...response,threadId:"thread:other"},{...response,action:"approve"},{...response,question_event_id:"unbound"}]) {
  expect(WorkRelayToolsCallRequestSchema.safeParse(call(invalid)).success).toBe(false);
 }
 const pending={gateId,requestId:request_id,class:"question",questionStatus:"pending",questionId:response.question_id,questionText:"What color?",questions:[{id:"q",question:"What color?",options:[]}]};
 expect(WorkRelayQuestionResultSchema.safeParse(pending).success).toBe(true);
 expect(WorkRelayQuestionResultSchema.safeParse({...pending,approvalId:"a"}).success).toBe(false);
 expect(WorkRelayQuestionResultSchema.safeParse({...pending,questionText:undefined}).success).toBe(false);
 expect(WorkRelayQuestionResultSchema.safeParse({...pending,questions:[...pending.questions,{...pending.questions[0],id:"q2"}]}).success).toBe(false);
});

it("uses the account report contract for relay catalogs",()=>{
 expect(WorkRelaySubscriptionReportSchema).toBe(AccountPlanFactReportSchema);
 expect(WorkRelaySubscriptionReportReplySchema).toBe(AccountPlanFactReportReplySchema);
 const report={...gateId,provider:"claude",state:"connected",observedAt:1,models:[{id:"opus",displayName:"Opus"}]};
 expect(WorkRelaySubscriptionReportSchema.safeParse(report).success).toBe(true);
 expect(WorkRelaySubscriptionReportSchema.safeParse({...report,models:["opus"]}).success).toBe(false);
 expect(WorkRelaySubscriptionReportSchema.safeParse({...report,state:"disconnected"}).success).toBe(false);
 expect(WorkRelaySubscriptionReportSchema.safeParse({...report,state:"disconnected",models:[]}).success).toBe(true);
});
