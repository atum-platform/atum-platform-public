import { MatrixAuthorityError, type MasAuthority, type MatrixAuthorityConfig, type Rpc } from "./matrix-authority.ts";
import { cloudBody, cloudFailure, cloudReply } from "./matrix-cloud-domain.ts";
import { cloudControllerCredentials } from "./matrix-cloud-controller.ts";

const UUID = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/;
const USER = /^@[^\s:]{1,255}:[^\s]{1,255}$/;
const MAS_USER = /^[A-Za-z0-9]{1,64}$/;
const ROOM = /^![^\s:]{1,255}:[^\s]{1,255}$/;
const MAS_MEMBER_CONCURRENCY = 8;
const object = (v:unknown): v is Record<string,unknown> => !!v && typeof v==="object" && !Array.isArray(v);
function exact(v:Record<string,unknown>,keys:string[]) {
  if(Object.keys(v).sort().join(",")!==[...keys].sort().join(",")) throw new MatrixAuthorityError(400);
}
function projection(value:unknown,companyId:string,projectId:string,issuer:string) {
  if(!object(value) || value.schemaVersion!==1 || value.companyId!==companyId || value.projectId!==projectId ||
    value.issuer!==issuer || !Number.isSafeInteger(value.authorityGeneration) || Number(value.authorityGeneration)<1 ||
    !Number.isSafeInteger(value.reconciledGeneration) || Number(value.reconciledGeneration)<0 ||
    !["new","unknown","bound"].includes(String(value.createState)) ||
    !UUID.test(String(value.attemptId)) || !UUID.test(String(value.managerPrincipal)) || !UUID.test(String(value.servicePrincipal)) ||
    !MAS_USER.test(String(value.managerMasUser)) || !MAS_USER.test(String(value.serviceMasUser)) ||
    !USER.test(String(value.managerUserId)) || !USER.test(String(value.serviceUserId)) || value.managerUserId===value.serviceUserId ||
    typeof value.displayName!=="string" || value.displayName.length<1 || value.displayName.length>120 ||
    (value.roomId!==null && (typeof value.roomId!=="string" || !ROOM.test(value.roomId))) ||
    (value.createState==="bound")!==(value.roomId!==null) || !Array.isArray(value.members) || value.members.length>100)
    throw new MatrixAuthorityError(503);
  const members=value.members.map(member=> {
    if(!object(member) || Object.keys(member).sort().join(",")!=="masUser,principal" ||
      !UUID.test(String(member.principal)) || !MAS_USER.test(String(member.masUser))) throw new MatrixAuthorityError(503);
    return {principal:member.principal as string,masUser:member.masUser as string};
  });
  if(new Set(members.map(m=>m.principal)).size!==members.length || new Set(members.map(m=>m.masUser)).size!==members.length)
    throw new MatrixAuthorityError(503);
  return {schemaVersion:1 as const,companyId,projectId,issuer,authorityGeneration:Number(value.authorityGeneration),
    reconciledGeneration:Number(value.reconciledGeneration),createState:value.createState as "new"|"unknown"|"bound",
    attemptId:String(value.attemptId),managerPrincipal:String(value.managerPrincipal),servicePrincipal:String(value.servicePrincipal),
    managerMasUser:String(value.managerMasUser),serviceMasUser:String(value.serviceMasUser),
    managerUserId:String(value.managerUserId),serviceUserId:String(value.serviceUserId),
    displayName:value.displayName,roomId:value.roomId as string|null,members};
}

/** Bound administrative fan-out while preserving SQL's full roster as the readiness authority. */
async function mapBounded<T,R>(values:readonly T[],limit:number,fn:(value:T)=>Promise<R>):Promise<R[]> {
  const output=new Array<R>(values.length);
  let next=0;
  const worker=async()=>{
    while(true) {
      const index=next++;
      if(index>=values.length) return;
      output[index]=await fn(values[index]!);
    }
  };
  await Promise.all(Array.from({length:Math.min(limit,values.length)},worker));
  return output;
}

/** Trusted room manager only. Current credential/company bindings remain SQL authority. */
export function matrixCompanyRoomController(config:Pick<MatrixAuthorityConfig,"issuer">,mas:MasAuthority,rpc:Rpc,enabled:()=>boolean) {
  return async (request:Request):Promise<Response> => {
    try {
      if(!enabled()) throw new MatrixAuthorityError(503);
      const {controller,digest}=cloudControllerCredentials(request);
      if(new URL(request.url).search || request.method!=="POST") throw new MatrixAuthorityError(400);
      const body=await cloudBody(request);
      exact(body,["companyId","projectId","input"]);
      if(typeof body.companyId!=="string" || !UUID.test(body.companyId) || typeof body.projectId!=="string" ||
        !UUID.test(body.projectId) || !object(body.input)) throw new MatrixAuthorityError(400);
      const input=body.input;
      const fields: Record<string,string[]>={plan:["operation"],"begin-create":["operation","attemptId","authorityGeneration"],
        bind:["operation","attemptId","roomId"],reconciled:["operation","attemptId","roomId","authorityGeneration","memberPrincipals"]};
      if(typeof input.operation!=="string" || !Object.hasOwn(fields,input.operation)) throw new MatrixAuthorityError(400);
      exact(input,fields[input.operation]!);
      if(input.operation!=="plan" && (typeof input.attemptId!=="string" || !UUID.test(input.attemptId))) throw new MatrixAuthorityError(400);
      if(["begin-create","reconciled"].includes(input.operation) &&
        (!Number.isSafeInteger(input.authorityGeneration) || Number(input.authorityGeneration)<1)) throw new MatrixAuthorityError(400);
      if(["bind","reconciled"].includes(input.operation) && (typeof input.roomId!=="string" || !ROOM.test(input.roomId)))
        throw new MatrixAuthorityError(400);
      if(input.operation==="reconciled" && (!Array.isArray(input.memberPrincipals) || input.memberPrincipals.length>100 ||
        input.memberPrincipals.some(p=>typeof p!=="string" || !UUID.test(p)) || new Set(input.memberPrincipals).size!==input.memberPrincipals.length))
        throw new MatrixAuthorityError(400);
      const invoke=(i:Record<string,unknown>)=>rpc("company_room_controller",{p_controller:controller,p_credential_digest:digest,
        p_company:body.companyId,p_project:body.projectId,p_input:i});
      // Fresh MAS status/identity reads precede external membership work. No
      // service role, operator credential or MAS subjects leave this adapter.
      const current=projection(await invoke({operation:"plan"}),body.companyId,body.projectId,config.issuer);
      if(!mas.userMatrixId) throw new MatrixAuthorityError(503);
      const required = await Promise.all([
        {masUser:String(current.managerMasUser),expected:String(current.managerUserId)},
        {masUser:String(current.serviceMasUser),expected:String(current.serviceUserId)},
      ].map(async participant=>{
        const binding={issuer:config.issuer,masUser:participant.masUser};
        if(await mas.userStatus(binding)!=="active") throw new MatrixAuthorityError(403);
        const userId=await mas.userMatrixId!(binding);
        if(!USER.test(userId) || participant.expected!==undefined && userId!==participant.expected) throw new MatrixAuthorityError(503);
        return userId;
      }));
      // A locked/deactivated human must be removed from Matrix promptly, but
      // may still be present in the C1 roster. Exclude it from the manager's
      // target so reconciliation can ban it (and any separately removed
      // member). The later SQL `reconciled` call still compares against that
      // complete roster and therefore cannot mark the room ready.
      const members=(await mapBounded(current.members,MAS_MEMBER_CONCURRENCY,async member=>{
        const binding={issuer:config.issuer,masUser:member.masUser};
        const status=await mas.userStatus(binding);
        if(status==="locked" || status==="deactivated") return null;
        if(status!=="active") throw new MatrixAuthorityError(503);
        const userId=await mas.userMatrixId!(binding);
        if(!USER.test(userId)) throw new MatrixAuthorityError(503);
        return {principal:member.principal,userId};
      })).filter((member):member is {principal:string;userId:string}=>member!==null);
      if(new Set([...required,...members.map(member=>member.userId)]).size!==required.length+members.length) throw new MatrixAuthorityError(503);
      if(members.length!==current.members.length) {
        // This internal operation withdraws an old full-roster witness before
        // any external room mutation. It is intentionally not accepted from
        // HTTP input, and never changes the C1 roster or the human principal.
        projection(await invoke({operation:"invalidate"}),body.companyId,body.projectId,config.issuer);
        // A delayed full-roster ACK from before the MAS lock must not restore
        // the witness either; SQL cannot independently observe MAS status.
        if(input.operation==="reconciled") throw new MatrixAuthorityError(403);
      }
      if(input.operation==="begin-create") {
        const result=await invoke(input);
        if(!object(result) || Object.keys(result).sort().join(",")!=="attemptId,createAllowed,schemaVersion" ||
          result.schemaVersion!==1 || result.attemptId!==input.attemptId || typeof result.createAllowed!=="boolean") throw new MatrixAuthorityError(503);
        return cloudReply(result);
      }
      const result=projection(await invoke(input),body.companyId,body.projectId,config.issuer);
      // An authority change during MAS lookups cannot carry the old resolved
      // audience into a new generation. The caller must fetch a fresh plan.
      if(result.authorityGeneration!==current.authorityGeneration || result.managerPrincipal!==current.managerPrincipal ||
        result.servicePrincipal!==current.servicePrincipal || JSON.stringify(result.members)!==JSON.stringify(current.members))
        throw new MatrixAuthorityError(403);
      return cloudReply({schemaVersion:1,companyId:result.companyId,projectId:result.projectId,
        authorityGeneration:result.authorityGeneration,displayName:result.displayName,
        managerPrincipal:result.managerPrincipal,managerUserId:required[0],servicePrincipal:result.servicePrincipal,serviceUserId:required[1],
        members,
        attemptId:result.attemptId,createState:result.createState,roomId:result.roomId,reconciledGeneration:result.reconciledGeneration});
    } catch(error) {return cloudFailure(error, true);}
  };
}
