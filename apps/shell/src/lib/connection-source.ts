import {BoundaryError, type ConnectionServices} from './connection-device-flow.ts';
/** runtime must be an owned, eligible G12 snapshot intersected with operator enrollment.
 * Identity values come from platform MAS bindings, never request JSON. */
export interface PlatformStopReaders {
 runtime(owner:string,agent:string):Promise<unknown>;
 primaryRuntime?(owner:string):Promise<unknown>;
 identities(owner:string,agent:string):Promise<unknown>;
 roomEvent(room:string,event:string):Promise<unknown>;
 roomState(room:string):Promise<unknown>;
}
const object=(value:unknown):value is Record<string,unknown> => !!value && typeof value==='object' && !Array.isArray(value);
/** Verify runtime ownership for both sources. Matrix additionally uses the existing
 * Synapse event and membership checks. Hermes verifies the exact schedule admission. */
export function trustedStopResolver(read:PlatformStopReaders):ConnectionServices['resolveStop'] {
 return async(owner,input)=>{
  if(input.operationId!==undefined || !input.source) throw new BoundaryError(400);
  const sourceTarget=input.source;
  if (!('kind' in sourceTarget)) {
   const {room,event}=sourceTarget;
   if(!/^![!-9;-~]+:[!-~]+$/u.test(room) || room.length>1024 || !/^\$[!-~]+$/u.test(event) || event.length>1024)
    throw new BoundaryError(400);
  }
  const runtime=await read.runtime(owner,input.agent);
  if(!object(runtime) || runtime.owner!==owner || runtime.agent!==input.agent || runtime.runtime!=='hermes')
   throw new BoundaryError(403);
  if ('kind' in sourceTarget) return {owner,agent:input.agent,requestId:input.requestId,source:sourceTarget};
  const {room,event}=sourceTarget;
  const ids=await read.identities(owner,input.agent);
  const user=/^@[!-9;-~]+:[!-~]+$/u;
  if(!object(ids) || ids.owner!==owner || ids.agent!==input.agent
   || typeof ids.ownerMatrixUser!=='string' || !user.test(ids.ownerMatrixUser)
   || typeof ids.agentMatrixUser!=='string' || !user.test(ids.agentMatrixUser)
   || ids.ownerMatrixUser===ids.agentMatrixUser) throw new BoundaryError(403);
  const [context,state]=await Promise.all([read.roomEvent(room,event),read.roomState(room)]);
  if(context===null) throw new BoundaryError(403);
  if(!object(context) || !object(context.event) || !object(state) || !Array.isArray(state.state)) throw new BoundaryError(503);
  const source=context.event;
  if(source.event_id!==event || source.room_id!==room || source.sender!==ids.ownerMatrixUser
   || object(source.unsigned) && source.unsigned.redacted_because!==undefined) throw new BoundaryError(403);
  const memberships=state.state.filter(value=>object(value) && value.type==='m.room.member' && value.state_key===ids.agentMatrixUser);
  // A malformed/duplicated membership cannot prove join.
  if(memberships.length!==1 || !object(memberships[0]) || !object(memberships[0].content)
   || memberships[0].content.membership!=='join') throw new BoundaryError(403);
  return {owner,agent:input.agent,requestId:input.requestId,room_id:room,source_event_id:event};
 };
}
