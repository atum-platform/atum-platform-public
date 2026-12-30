import {trustedDeskResolver} from './host-desk.ts';
import {createHash,randomUUID} from 'node:crypto';
import {isDeepStrictEqual} from 'node:util';
import {HostAgentControlRequestSchema,HostAgentControlResponseSchema,HOST_DESK_MAX_BYTES,HOST_ROUTINE_REQUEST_MAX_BYTES,HOST_ROUTINE_RESPONSE_MAX_BYTES,type HostAgentControlRequest,type HostAgentControlHostRequest} from '@atum/protocol';
import {BoundaryError,bridgeHeader,bridgeVersion,boundedBody,checkRequest,objectBody,ownerSession,reply,failure,type ConnectionServices} from './connection-device-flow.ts';
export type AgentControlTarget = HostAgentControlHostRequest & {computer:string;incarnation:string;generation:number};
/** Controls are cheaper to repeat than a read and exist in independent clusters, so they get their
 *  own budget instead of the desk read cooldown: at most AGENT_CONTROL_LIMIT per
 *  AGENT_CONTROL_WINDOW_SECONDS for one (owner, agent, action, job). A pause, a resume and a routine
 *  switch never consume each other's or a panel read's admission. */
export const AGENT_CONTROL_LIMIT = 4;
export const AGENT_CONTROL_WINDOW_SECONDS = 10;
/** Bucket in the shared atum.rate_limits store. Native job ids reach 512 characters, so that
 *  dimension is hashed to keep the key inside the 256-character bucket column. */
export function agentControlBucket(owner:string,input:HostAgentControlRequest):string{
 const command=input.action==='routine_editor'?input.command:undefined;
 const id=command && 'routineId' in command ? command.routineId : 'job' in input ? input.job : undefined;
 const job=id ? ':'+createHash('sha256').update(id).digest('hex').slice(0,32) : '';
 return `host-agent-control:${owner}:${input.agent}:${command?.operation??input.action}${job}`;
}
/** Reuse the desk's current-binding and operator-enrollment authority checks. */
export function trustedAgentControlResolver(...args: Parameters<typeof trustedDeskResolver>) {
 const resolve=trustedDeskResolver(...args);
 return async(owner:string,input:HostAgentControlRequest,requestId:string):Promise<AgentControlTarget>=>{
  const {read,...binding}=await resolve(owner,{agent:input.agent,read:'schedule'},requestId);
  return {...binding,...input};
 };
}
export function createAgentControlRoute(services:ConnectionServices){
 return async(request:Request):Promise<Response>=>{
  let owner:string|undefined,input:HostAgentControlRequest|undefined,bytes=0,status=503;
  try {
   // The native main-process caller always uses the Stop bearer path; no anonymous cookie fallback.
   if(!request.headers.has('authorization')) throw new BoundaryError(401);
   owner=await ownerSession(request,services,{ownerBearer:true});checkRequest(request);
   if(!await services.authorizeOwner(owner)) throw new BoundaryError(403);
   const parsed=HostAgentControlRequestSchema.safeParse(await objectBody(request,HOST_ROUTINE_REQUEST_MAX_BYTES));
   if(!parsed.success) throw new BoundaryError(400);
   input=parsed.data;
   if(!services.resolveAgentControl || !services.agentControl || !services.admitAgentControl) throw new BoundaryError(503);
   const target=await services.resolveAgentControl(owner,input,randomUUID());
   if(target.owner!==owner || target.agent!==input.agent || target.action!==input.action || ('job' in target?target.job:undefined)!==('job' in input?input.job:undefined)) throw new BoundaryError(403);
   if(input.action==='routine_editor' && (target.action!=='routine_editor' || !isDeepStrictEqual(target.command,input.command))) throw new BoundaryError(403);
   if(!await services.admitAgentControl(owner,input)) throw new BoundaryError(429);
   const response=await services.agentControl(target);
   if(response.headers.get(bridgeHeader)!==bridgeVersion) throw new BoundaryError(503);
   if(!response.ok) throw new BoundaryError([400,403,404,409].includes(response.status)?response.status:503);
   if(!/^application\/json(?:\s*;|$)/i.test(response.headers.get('content-type')??'')) throw new BoundaryError(503);
   let body:string;
   try {body=await boundedBody(response,input.action==='routine_editor'?HOST_ROUTINE_RESPONSE_MAX_BYTES:HOST_DESK_MAX_BYTES);bytes=Buffer.byteLength(body);}catch{throw new BoundaryError(503);}
   let value:unknown;try{value=JSON.parse(body);}catch{throw new BoundaryError(503);}
   const checked=HostAgentControlResponseSchema.safeParse(value);
   if(!checked.success || checked.data.action!==input.action) throw new BoundaryError(503);
   if(input.action==='routine_editor' && checked.data.action==='routine_editor'){
    const command=input.command, answer=checked.data;
    const valid=command.operation==='list' ? 'routines' in answer
     : command.operation==='runs' ? 'runs' in answer
     : command.operation==='delete' ? 'deleted' in answer && answer.deleted.id===command.routineId
     : 'routine' in answer && (command.operation==='create' || answer.routine.id===command.routineId);
    if(!valid) throw new BoundaryError(503);
   }
   const result=reply(checked.data);status=result.status;return result;
  }catch(error){const result=failure(error);status=result.status;return result;}
  finally {console.info('host_agent_control',{ownerDigest:owner?createHash('sha256').update(owner).digest('hex'):undefined,agent:input?.agent,action:input?.action,bytes,status});}
 };
}
