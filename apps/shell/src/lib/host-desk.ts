import {createHash,randomUUID} from 'node:crypto';
import {HostDeskRequestSchema,HostDeskResponseSchema,HOST_DESK_MAX_BYTES,type HostDeskRequest,type HostDeskHostRequest} from '@atum/protocol';
import {BoundaryError,bridgeHeader,bridgeVersion,boundedBody,checkRequest,objectBody,ownerSession,reply,failure,type ConnectionServices} from './connection-device-flow.ts';
export type DeskTarget = HostDeskHostRequest & {computer:string;incarnation:string;generation:number};
interface DeskEnrollment {computer:string;incarnation:string;owners:readonly string[]}
/** Same eligible G12 snapshot and operator enrollment intersection used by Stop. */
export function trustedDeskResolver(runtime:(owner:string,agent:string)=>Promise<unknown>,enrollments:()=>Promise<readonly DeskEnrollment[]>) {
 return async(owner:string,input:HostDeskRequest,requestId:string):Promise<DeskTarget>=>{
  const row=await runtime(owner,input.agent) as Record<string,unknown>|null;
  if(!row || row.owner!==owner || row.agent!==input.agent || row.runtime!=='hermes' || row.audience!=='owner'
   || !Number.isSafeInteger(row.generation) || (row.generation as number)<0
   || !(await enrollments()).some(host=>host.computer===row.computer && host.incarnation===row.incarnation && host.owners.includes(owner))) throw new BoundaryError(403);
  if(row.state==='moving') throw new BoundaryError(409);
  if(row.state!=='active') throw new BoundaryError(403);
  return {...input,owner,requestId,computer:row.computer as string,incarnation:row.incarnation as string,generation:row.generation as number};
 };
}
export function createDeskRoute(services:ConnectionServices){
 return async(request:Request):Promise<Response>=>{
  let owner:string|undefined,input:HostDeskRequest|undefined,bytes=0,status=503;
  try {
   // The native main-process caller always uses the Stop bearer path; no anonymous cookie fallback.
   if(!request.headers.has('authorization')) throw new BoundaryError(401);
   owner=await ownerSession(request,services,{ownerBearer:true});checkRequest(request);
   if(!await services.authorizeOwner(owner)) throw new BoundaryError(403);
   const parsed=HostDeskRequestSchema.safeParse(await objectBody(request));
   if(!parsed.success) throw new BoundaryError(400);
   input=parsed.data;
   if(!services.resolveDesk || !services.desk || !services.admitDesk) throw new BoundaryError(503);
   const target=await services.resolveDesk(owner,input,randomUUID());
   if(target.owner!==owner || target.agent!==input.agent || target.read!==input.read || ('summary' in target?target.summary:undefined)!==('summary' in input?input.summary:undefined) || ('path' in target?target.path:undefined)!==('path' in input?input.path:undefined)) throw new BoundaryError(403);
   if(!await services.admitDesk(owner,input)) throw new BoundaryError(429);
   const response=await services.desk(target);
   if(response.headers.get(bridgeHeader)!==bridgeVersion) throw new BoundaryError(503);
   if(!response.ok) throw new BoundaryError([403,404,409].includes(response.status)?response.status:503);
   if(!/^application\/json(?:\s*;|$)/i.test(response.headers.get('content-type')??'')) throw new BoundaryError(503);
   let body:string;
   try {body=await boundedBody(response,HOST_DESK_MAX_BYTES);bytes=Buffer.byteLength(body);}catch{throw new BoundaryError(503);}
   let value:unknown;try{value=JSON.parse(body);}catch{throw new BoundaryError(503);}
   const checked=HostDeskResponseSchema.safeParse(value);
   if(!checked.success || checked.data.read!==input.read) throw new BoundaryError(503);
   if(checked.data.read==='files'){
    const [root,...parts]=('path' in input?input.path:undefined)?.split('/')??['home'];
    if(checked.data.root!==root || checked.data.path!==parts.join('/')) throw new BoundaryError(503);
   }
   // G14 redacts entries before egress. Never reinterpret or restore their content.
   const result=reply(checked.data);status=result.status;return result;
  }catch(error){const result=failure(error);status=result.status;return result;}
  finally {console.info('host_desk_read',{ownerDigest:owner?createHash('sha256').update(owner).digest('hex'):undefined,agent:input?.agent,read:input?.read,bytes,status});}
 };
}
