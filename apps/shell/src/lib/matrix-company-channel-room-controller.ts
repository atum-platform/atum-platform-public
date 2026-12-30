import { MatrixAuthorityError, type MasAuthority, type MatrixAuthorityConfig, type Rpc } from './matrix-authority.ts';
import {
  CompanyChannelCreateRecovery18RequestSchema,
  CompanyChannelCreateRecovery18ResponseSchema,
} from '@atum/protocol';
import { CloudAuthorityError } from './cloud-execution-authority.ts';
import { unavailableReasonOf } from './matrix-503-log.ts';
import { isRetained, keepSessionAfterRotation, type SessionOutcomeCode } from './session-rotation-keep.ts';
import { cloudBody, cloudFailure, cloudReply } from './matrix-cloud-domain.ts';
import { cloudControllerCredentials } from './matrix-cloud-controller.ts';

const UUID=/^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/;
const USER=/^@[!-9;-~]{1,255}:[!-~]{1,255}$/;
const ROOM=/^![!-9;-~]{1,255}:[!-~]{1,255}$/;
const LEASE=/^[A-Za-z0-9_-]{32,512}$/;
const DIGEST=/^[a-f0-9]{64}$/;
const SEALED=/^[A-Za-z0-9_-]{64,8192}$/;
const MAS_USER=/^[A-Za-z0-9]{1,64}$/;
const CURSOR=/^[A-Za-z0-9_-]{1,512}$/;
const MEMBER_REF=/^[A-Za-z0-9_-]{43}$/;
// 1.2 adds conversation targets. 1.3–1.5 add avatar, mentions and moderation fields.
// Conversation launch flags gate the targets, independently of channel plan support.
const ROOM_PLAN_VERSIONS=['1','1.1','1.2','1.3','1.4','1.5'] as const;
const ROOM_CONFLICT_REASONS=new Set(['stale_plan','target_mismatch','plan_too_large','mapping_unresolved',
  'witness_incomplete','unsupported_target_kind','participant_digest_mismatch']);
const object=(value:unknown):value is Record<string,unknown> =>
  Boolean(value && typeof value==='object' && !Array.isArray(value));
const generation=(value:unknown,zero=false):value is number =>
  typeof value==='number' && Number.isSafeInteger(value) && value>=(zero?0:1);
function exact(value:Record<string,unknown>,keys:readonly string[]) {
  if(Object.keys(value).sort().join(',')!==[...keys].sort().join(',')) throw new MatrixAuthorityError(400);
}
function failure(error:unknown):Response {
  if(error instanceof CloudAuthorityError)return cloudFailure(error, true);
  if(error instanceof MatrixAuthorityError&&error.status===409&&error.reason&&ROOM_CONFLICT_REASONS.has(error.reason))
    return cloudReply({error:'matrix_409',details:{reason:error.reason}},409);
  const status=error instanceof MatrixAuthorityError ? error.status : 503;
  const normalized=[400,403,404,409,429,503].includes(status) ? status : 503;
  const errcode=normalized===400?'matrix_invalid':normalized===403?'matrix_denied':normalized===404?'matrix_not_found':
    normalized===409?'matrix_conflict':normalized===429?'matrix_limit':'matrix_unavailable';
  const response=cloudReply({errcode,reason:errcode.slice(7),
    ...(normalized===503?{details:{reason:unavailableReasonOf(error)}}:{})},normalized);
  if(normalized===429) response.headers.set('Retry-After',String(Math.min(86400,Math.max(1,
    error instanceof MatrixAuthorityError && error.retryAfterSeconds!==undefined ? error.retryAfterSeconds : 3600))));
  return response;
}
interface Assignment {
  schemaVersion:1; executorId:string; managerPrincipal:string; managerUserId:string; deviceId:string;
  assignmentEpoch:number; storeGeneration:number; custodyGeneration:number;
  sessionState:'absent'|'active'|'recovery_needed'; trustState:'pending'|'active'|'recovery_needed';
  role:'shared_sdk_channel_room_manager'; capabilityProfile:'team_space_channel_rooms_only';
}
type RoomTarget={kind:'channel';channelId:string}|{kind:'conversation';conversationId:string;
  conversationKind:'dm'|'group_dm';participantSetDigest:string};
interface PrivateAssignment {assignment:Assignment;issuer:string;masUser:string;sessionId:string|null}
function privateAssignment(value:unknown,issuer:string):PrivateAssignment {
  if(!object(value) || Object.keys(value).sort().join(',')!=='_issuer,_masUser,_sessionId,manager,schemaVersion' ||
    value.schemaVersion!==1 || value._issuer!==issuer || !MAS_USER.test(String(value._masUser)) ||
    value._sessionId!==null && (typeof value._sessionId!=='string' || !/^[A-Za-z0-9]{1,255}$/.test(value._sessionId)) ||
    !object(value.manager)) throw new MatrixAuthorityError(503);
  const manager=value.manager;
  exact(manager,['schemaVersion','executorId','managerPrincipal','managerUserId','deviceId','assignmentEpoch',
    'storeGeneration','custodyGeneration','sessionState','trustState','role','capabilityProfile']);
  if(manager.schemaVersion!==1 || !UUID.test(String(manager.executorId)) || !UUID.test(String(manager.managerPrincipal)) ||
    !USER.test(String(manager.managerUserId)) || typeof manager.deviceId!=='string' || !/^[A-Z0-9_-]{1,128}$/.test(manager.deviceId) ||
    !generation(manager.assignmentEpoch) || !generation(manager.storeGeneration) || !generation(manager.custodyGeneration,true) ||
    !['absent','active','recovery_needed'].includes(String(manager.sessionState)) ||
    !['pending','active','recovery_needed'].includes(String(manager.trustState)) ||
    manager.role!=='shared_sdk_channel_room_manager' || manager.capabilityProfile!=='team_space_channel_rooms_only' ||
    manager.sessionState==='active' && value._sessionId===null ||
    manager.trustState==='active' && (manager.sessionState!=='active' || manager.custodyGeneration===0))
    throw new MatrixAuthorityError(503);
  return {assignment:manager as unknown as Assignment,issuer:value._issuer as string,
    masUser:value._masUser as string,sessionId:value._sessionId as string|null};
}
async function currentAssignment(config:Pick<MatrixAuthorityConfig,'issuer'>,mas:MasAuthority,rpc:Rpc,
  controller:string,digest:string):Promise<PrivateAssignment> {
  const binding=privateAssignment(await rpc('company_channel_manager_assignment',{
    p_controller:controller,p_credential_digest:digest,
  }),config.issuer);
  if(!mas.userMatrixId) throw new MatrixAuthorityError(503);
  const identity={issuer:binding.issuer,masUser:binding.masUser};
  const status=await mas.userStatus(identity);
  if(status==='locked' || status==='deactivated') throw new MatrixAuthorityError(403);
  if(status!=='active' || await mas.userMatrixId(identity)!==binding.assignment.managerUserId)
    throw new MatrixAuthorityError(503);
  return binding;
}

interface PrivateHuman {principal:string;masUser:string;userId:string}
interface PrivatePlan {
  raw:Record<string,unknown>; companyId:string;channelId:string;displayName:string;attemptId:string;
  state:'new'|'unknown'|'bound'|'ready'|'failed'|'archived';companyGeneration:number;channelGeneration:number;
  assignmentEpoch:number;managerUserId:string;activeHumans:Array<{principal:string;userId:string}>;
  excludedHumans:Array<{principal:string;userId:string}>;posting:'open'|'archived_read_only';roomId:string|null;
  staleMasHuman:boolean; adoption?:{participantSetDigest:string;roomDigest:string};
}
function privateHumans(value:unknown):PrivateHuman[] {
  if(!Array.isArray(value) || value.length>100) throw new MatrixAuthorityError(503);
  const humans=value.map(item=>{
    if(!object(item)) throw new MatrixAuthorityError(503);
    exact(item,['principal','masUser','userId']);
    if(!UUID.test(String(item.principal)) || !MAS_USER.test(String(item.masUser)) || !USER.test(String(item.userId)))
      throw new MatrixAuthorityError(503);
    return {principal:String(item.principal),masUser:String(item.masUser),userId:String(item.userId)};
  });
  if(new Set(humans.map(item=>item.principal)).size!==humans.length ||
    new Set(humans.map(item=>item.masUser)).size!==humans.length ||
    new Set(humans.map(item=>item.userId)).size!==humans.length ||
    humans.some((item,index)=>index>0 && item.principal<=humans[index-1]!.principal)) throw new MatrixAuthorityError(503);
  return humans;
}
async function mapBounded<T,R>(values:readonly T[],limit:number,fn:(value:T)=>Promise<R>):Promise<R[]> {
  const output=new Array<R>(values.length);let next=0;
  const worker=async()=>{while(true){const index=next++;if(index>=values.length)return;output[index]=await fn(values[index]!);}};
  await Promise.all(Array.from({length:Math.min(limit,values.length)},worker));return output;
}
function planState(raw:Record<string,unknown>):PrivatePlan['state'] {
  if(raw.roomState==='failed') return 'failed';
  if(raw.roomState==='ready') return raw.channelState==='archived'?'archived':'ready';
  if(raw.createState==='bound') return 'bound';
  if(raw.createState==='unknown') return 'unknown';
  return 'new';
}
async function resolvePlan(config:Pick<MatrixAuthorityConfig,'issuer'>,mas:MasAuthority,rpc:Rpc,
  controller:string,digest:string,companyId:string,channelId:string,assignment:Assignment):Promise<PrivatePlan> {
  const raw=await rpc('company_channel_room_lifecycle_v11',{p_controller:controller,p_credential_digest:digest,
    p_company:companyId,p_channel:channelId,p_input:{operation:'plan'}});
  if(!object(raw)) throw new MatrixAuthorityError(503);
  const fields=['schemaVersion','companyId','channelId','companyGeneration','channelGeneration','channelState','posting',
    'displayName','issuer','managerPrincipal','managerMasUser','managerUserId','assignmentEpoch','members','exclusions',
    'attemptId','createState','roomState','roomId','reconciledAuthorityGeneration','reconciledChannelGeneration',
    'reconciledManagerAssignmentEpoch','reconciledChannelState'];
  const adoption=raw.adoption;
  exact(raw,adoption===undefined?fields:[...fields,"adoption"]);
  if(adoption!==undefined && (!object(adoption) || !ROOM.test(String(raw.roomId)) ||
    raw.createState!=="bound" || !DIGEST.test(String(adoption.participantSetDigest)) ||
    !DIGEST.test(String(adoption.roomDigest)) || Object.keys(adoption).sort().join(",")!=="participantSetDigest,roomDigest"))
    throw new MatrixAuthorityError(503);
  if(raw.schemaVersion!==1 || raw.companyId!==companyId || raw.channelId!==channelId || raw.issuer!==config.issuer ||
    raw.managerPrincipal!==assignment.managerPrincipal || raw.managerUserId!==assignment.managerUserId ||
    raw.assignmentEpoch!==assignment.assignmentEpoch || !MAS_USER.test(String(raw.managerMasUser)) ||
    !UUID.test(String(raw.attemptId)) || !generation(raw.companyGeneration) || !generation(raw.channelGeneration) ||
    !['provisioning','active','archived'].includes(String(raw.channelState)) ||
    !['open','archived_read_only'].includes(String(raw.posting)) ||
    typeof raw.displayName!=='string' || raw.displayName.trim()!==raw.displayName || [...raw.displayName].length<1 ||
    [...raw.displayName].length>80 || /[\u0000-\u001F\u007F]/.test(raw.displayName) ||
    !['new','unknown','bound'].includes(String(raw.createState)) ||
    !['not_provisioned','provisioning','reconciling','failed','ready'].includes(String(raw.roomState)) ||
    raw.roomId!==null && !ROOM.test(String(raw.roomId))) throw new MatrixAuthorityError(503);
  const members=privateHumans(raw.members),excluded=privateHumans(raw.exclusions);
  let stale=false;
  const active:(PrivateHuman|null)[]=await mapBounded(members,8,async member=>{
    const identity={issuer:config.issuer,masUser:member.masUser};const status=await mas.userStatus(identity);
    if(status==='locked' || status==='deactivated'){stale=true;return null;}
    if(status!=='active' || !mas.userMatrixId) throw new MatrixAuthorityError(503);
    if(await mas.userMatrixId(identity)!==member.userId) throw new MatrixAuthorityError(503);
    return member;
  });
  const omitted=members.filter((_,index)=>active[index]===null);
  const excludedHumans=[...excluded,...omitted].sort((a,b)=>a.principal.localeCompare(b.principal));
  if(new Set([...active.filter((value):value is PrivateHuman=>value!==null),...excludedHumans].map(item=>item.userId)).size!==
    active.filter(value=>value!==null).length+excludedHumans.length) throw new MatrixAuthorityError(503);
  if(stale) await rpc('company_channel_room_lifecycle_v11',{p_controller:controller,p_credential_digest:digest,
    p_company:companyId,p_channel:channelId,p_input:{operation:'invalidate'}});
  const state=stale && raw.roomId!==null ? 'bound' : planState(raw);
  return {raw,companyId,channelId,displayName:String(raw.displayName),attemptId:String(raw.attemptId),state,
    companyGeneration:Number(raw.companyGeneration),channelGeneration:Number(raw.channelGeneration),
    assignmentEpoch:Number(raw.assignmentEpoch),managerUserId:String(raw.managerUserId),
    activeHumans:active.filter((value):value is PrivateHuman=>value!==null).map(({principal,userId})=>({principal,userId})),
    excludedHumans:excludedHumans.map(({principal,userId})=>({principal,userId})),
    posting:raw.posting as 'open'|'archived_read_only',roomId:raw.roomId as string|null,staleMasHuman:stale,
    ...(adoption===undefined?{}:{adoption:adoption as NonNullable<PrivatePlan["adoption"]>})};
}
function publicPlan(plan:PrivatePlan) {
  return {schemaVersion:1,companyId:plan.companyId,channelId:plan.channelId,displayName:plan.displayName,
    attemptId:plan.attemptId,state:plan.state,companyGeneration:plan.companyGeneration,
    channelGeneration:plan.channelGeneration,assignmentEpoch:plan.assignmentEpoch,
    managerUserId:plan.managerUserId,activeHumans:plan.activeHumans,excludedHumans:plan.excludedHumans,
    posting:plan.posting,roomId:plan.roomId,...(plan.adoption?{adoption:plan.adoption}:{})};
}
function decodeCursor(value:string|null):{rank:number;companyId:string;channelId:string}|null {
  if(value===null)return null;if(!CURSOR.test(value))throw new MatrixAuthorityError(400);
  try{const parsed=JSON.parse(Buffer.from(value,'base64url').toString('utf8'));
    if(!object(parsed))throw Error();exact(parsed,['rank','companyId','channelId']);
    if(!generation(parsed.rank)||!UUID.test(String(parsed.companyId))||!UUID.test(String(parsed.channelId)))throw Error();
    return {rank:Number(parsed.rank),companyId:String(parsed.companyId),channelId:String(parsed.channelId)};
  }catch(error){if(error instanceof MatrixAuthorityError)throw error;throw new MatrixAuthorityError(400);}
}
function encodeCursor(value:unknown):string|null {
  if(value===null)return null;if(!object(value))throw new MatrixAuthorityError(503);exact(value,['rank','companyId','channelId']);
  if(!generation(value.rank)||!UUID.test(String(value.companyId))||!UUID.test(String(value.channelId)))throw new MatrixAuthorityError(503);
  const encoded=Buffer.from(JSON.stringify(value)).toString('base64url');if(!CURSOR.test(encoded))throw new MatrixAuthorityError(503);return encoded;
}

function decodeConversationCursor(value:string|null):{companyId:string;conversationId:string}|null {
  if(value===null)return null;if(!CURSOR.test(value))throw new MatrixAuthorityError(400);
  try{const parsed=JSON.parse(Buffer.from(value,'base64url').toString('utf8'));
    if(!object(parsed))throw Error();exact(parsed,['companyId','conversationId']);
    if(!UUID.test(String(parsed.companyId))||!UUID.test(String(parsed.conversationId)))throw Error();
    return {companyId:String(parsed.companyId),conversationId:String(parsed.conversationId)};
  }catch(error){if(error instanceof MatrixAuthorityError)throw error;throw new MatrixAuthorityError(400);}
}
function encodeConversationCursor(value:unknown):string|null {
  if(value===null)return null;if(!object(value))throw new MatrixAuthorityError(503);
  try{exact(value,['companyId','conversationId']);}catch{throw new MatrixAuthorityError(503);}
  if(!UUID.test(String(value.companyId))||!UUID.test(String(value.conversationId)))throw new MatrixAuthorityError(503);
  const encoded=Buffer.from(JSON.stringify(value)).toString('base64url');
  if(!CURSOR.test(encoded))throw new MatrixAuthorityError(503);return encoded;
}

function roomTarget(value:unknown):RoomTarget {
  if(!object(value))throw new MatrixAuthorityError(400);
  if(value.kind==='channel'){
    exact(value,['kind','channelId']);if(!UUID.test(String(value.channelId)))throw new MatrixAuthorityError(400);
    return {kind:'channel',channelId:String(value.channelId)};
  }
  if(value.kind==='conversation'){
    exact(value,['kind','conversationId','conversationKind','participantSetDigest']);
    if(!UUID.test(String(value.conversationId))||!['dm','group_dm'].includes(String(value.conversationKind))||
      !DIGEST.test(String(value.participantSetDigest)))throw new MatrixAuthorityError(400);
    return {kind:'conversation',conversationId:String(value.conversationId),
      conversationKind:value.conversationKind as 'dm'|'group_dm',participantSetDigest:String(value.participantSetDigest)};
  }
  throw new MatrixAuthorityError(409,undefined,undefined,undefined,'unsupported_target_kind');
}
function sameTarget(left:RoomTarget,right:RoomTarget):boolean {return JSON.stringify(left)===JSON.stringify(right);}
function responseTarget(value:unknown):RoomTarget {
  try{return roomTarget(value);}catch{throw new MatrixAuthorityError(503);}
}
function conversationWorkItem(value:unknown):{companyId:string;target:Extract<RoomTarget,{kind:'conversation'}>} {
  if(!object(value))throw new MatrixAuthorityError(503);
  try{exact(value,['companyId','target']);}catch{throw new MatrixAuthorityError(503);}
  const target=responseTarget(value.target);
  if(!UUID.test(String(value.companyId))||target.kind!=='conversation')throw new MatrixAuthorityError(503);
  return {companyId:String(value.companyId),target};
}
function conversationLifecycle(value:unknown,companyId:string,target:Extract<RoomTarget,{kind:'conversation'}>,
  assignment:Assignment,operation?:'begin_create'|'bind'):Record<string,unknown> {
  if(!object(value))throw new MatrixAuthorityError(503);
  const fields=['schemaVersion','companyId','target','attemptId','state','companyGeneration','targetGeneration',
    'assignmentEpoch','managerUserId','roomId','roomDigest',...(operation?['operation']:[]),
    ...(operation==='begin_create'?['createAllowed']:[])];
  try{exact(value,fields);}catch{throw new MatrixAuthorityError(503);}
  const actual=responseTarget(value.target);const bound=['bound','ready'].includes(String(value.state));
  if(actual.kind!=='conversation'||value.schemaVersion!==2||value.companyId!==companyId||!sameTarget(actual,target)||
    !UUID.test(String(value.attemptId))||!['new','unknown','bound','ready','failed'].includes(String(value.state))||
    !generation(value.companyGeneration)||!generation(value.targetGeneration)||
    value.assignmentEpoch!==assignment.assignmentEpoch||value.managerUserId!==assignment.managerUserId||
    value.roomId!==null&&!ROOM.test(String(value.roomId))||value.roomDigest!==null&&!DIGEST.test(String(value.roomDigest))||
    bound!==(value.roomId!==null&&value.roomDigest!==null)||!bound&&(value.roomId!==null||value.roomDigest!==null)||
    operation!==undefined&&value.operation!==operation||operation==='begin_create'&&typeof value.createAllowed!=='boolean')
    throw new MatrixAuthorityError(503);
  return value;
}
function exactStrings(value:unknown,pattern:RegExp,max:number):string[] {
  if(!Array.isArray(value)||value.length>max||value.some(item=>typeof item!=='string'||!pattern.test(item))||
    new Set(value).size!==value.length)throw new MatrixAuthorityError(400);
  return value;
}
function exactObjects(value:unknown,max:number,parse:(item:Record<string,unknown>)=>void):Record<string,unknown>[] {
  if(!Array.isArray(value)||value.length>max)throw new MatrixAuthorityError(503);
  return value.map(item=>{if(!object(item))throw new MatrixAuthorityError(503);parse(item);return item;});
}
function roomPlan(value:unknown,schema:2|3|4|5|6,companyId:string,target:RoomTarget):Record<string,unknown> {
  if(!object(value))throw new MatrixAuthorityError(503);
  const legacy=schema===2;
  const common=['schemaVersion','companyId',legacy?'channelId':'target','companyGeneration',
    legacy?'channelGeneration':'targetGeneration','planGeneration','desiredRecipients','exclusions',
    'unresolvedAdmissions','possibleGrants','action','metadata',...(schema>=5?['roomMentionUserIds']:[]),...(schema===6?['announcement','postingUserIds']:[])];
  exact(value,common);
  const actual=legacy?roomTarget({kind:'channel',channelId:value.channelId}):roomTarget(value.target);
  if(value.schemaVersion!==schema||value.companyId!==companyId||!sameTarget(actual,target)||
    !generation(value.companyGeneration)||!generation(value[legacy?'channelGeneration':'targetGeneration'])||
    !generation(value.planGeneration)||!['reconcile','archive','restore'].includes(String(value.action))||!object(value.metadata))
    throw new MatrixAuthorityError(503);
  const recipients=exactObjects(value.desiredRecipients,100,item=>{
    exact(item,['memberRef','admissionEpoch','admissionGeneration','principal','userId']);
    if(!MEMBER_REF.test(String(item.memberRef))||!generation(item.admissionEpoch)||!generation(item.admissionGeneration)||
      !UUID.test(String(item.principal))||!USER.test(String(item.userId)))throw new MatrixAuthorityError(503);
  });
  const exclusions=exactObjects(value.exclusions,100,item=>{
    const identified='principal' in item||'userId' in item;
    exact(item,['memberRef','admissionEpoch','reason',...(identified?['principal','userId']:[])]);
    if(!MEMBER_REF.test(String(item.memberRef))||!generation(item.admissionEpoch)||
      !['left','removed','company_removed','epoch_changed'].includes(String(item.reason))||
      identified&&(!UUID.test(String(item.principal))||!USER.test(String(item.userId))))throw new MatrixAuthorityError(503);
  });
  const unresolved=exactObjects(value.unresolvedAdmissions,100,item=>{
    exact(item,['memberRef','admissionEpoch','reason']);
    if(!MEMBER_REF.test(String(item.memberRef))||!generation(item.admissionEpoch)||
      !['missing_matrix_mapping','invitation_uncertain'].includes(String(item.reason)))throw new MatrixAuthorityError(503);
  });
  const grants=exactObjects(value.possibleGrants,200,item=>{
    const identified='principal' in item;
    exact(item,['memberRef','admissionEpoch',...(identified?['principal']:[]),'userId','source']);
    if(!MEMBER_REF.test(String(item.memberRef))||!generation(item.admissionEpoch)||
      !['acknowledged','issued','uncertain'].includes(String(item.source))||!USER.test(String(item.userId))||
      identified&&!UUID.test(String(item.principal)))throw new MatrixAuthorityError(503);
  });
  const metadata=value.metadata;
  exact(metadata,['displayName','topic','posting','metadataRevision',...(schema>=4?['avatarUri','avatarRevision']:[])]);
  const roomMentionUserIds=schema>=5?exactStrings(value.roomMentionUserIds,USER,100):[];
  if(schema===6) {
    const posters=exactStrings(value.postingUserIds,USER,100);
    if(typeof value.announcement!=='boolean'||(!value.announcement&&posters.length>0)
      || target.kind==='conversation'&&value.announcement
      || posters.some((id,index)=>index>0&&id<=posters[index-1]!||!recipients.some(recipient=>recipient.userId===id)))
      throw new MatrixAuthorityError(503);
  }
  if(typeof metadata.displayName!=='string'||metadata.displayName.trim()!==metadata.displayName||
    [...metadata.displayName].length<1||[...metadata.displayName].length>80||/[\u0000-\u001F\u007F]/.test(metadata.displayName)||
    typeof metadata.topic!=='string'||[...metadata.topic].length>250||/[\u0000-\u0009\u000B-\u001F\u007F]/.test(metadata.topic)||
    !['enabled','archived_read_only','participant_read_only'].includes(String(metadata.posting))||
    metadata.posting==='participant_read_only'&&target.kind!=='conversation'||!generation(metadata.metadataRevision)||
    schema>=4&&(!generation(metadata.avatarRevision,true)||
      metadata.avatarUri!==null&&(typeof metadata.avatarUri!=='string'||!/^mxc:\/\/[A-Za-z0-9._-]{1,255}\/[A-Za-z0-9_-]{1,255}$/.test(metadata.avatarUri))||
      target.kind==='conversation'&&(metadata.avatarUri!==null||metadata.avatarRevision!==0)||
      target.kind==='channel'&&((metadata.avatarUri===null)!==(metadata.avatarRevision===0)))||
    (value.action==='archive')!==(metadata.posting==='archived_read_only')||
    new Set(recipients.map(item=>item.memberRef)).size!==recipients.length||
    new Set(recipients.map(item=>item.principal)).size!==recipients.length||
    new Set(recipients.map(item=>item.userId)).size!==recipients.length||
    new Set(exclusions.map(item=>`${item.memberRef}:${item.admissionEpoch}`)).size!==exclusions.length||
    new Set(unresolved.map(item=>`${item.memberRef}:${item.admissionEpoch}`)).size!==unresolved.length||
    new Set(grants.map(item=>`${item.memberRef}:${item.admissionEpoch}:${item.userId}`)).size!==grants.length||
    schema>=5&&(roomMentionUserIds.some((id,index)=>index>0&&id<=roomMentionUserIds[index-1]!)||
      target.kind==='conversation'&&roomMentionUserIds.length>0||
      roomMentionUserIds.some(id=>!recipients.some(recipient=>recipient.userId===id))))
    throw new MatrixAuthorityError(503);
  return value;
}
function reconciled(value:unknown,schema:2|3|4|5|6,companyId:string,target:RoomTarget,planGeneration:number):Record<string,unknown> {
  if(!object(value))throw new MatrixAuthorityError(503);
  exact(value,['schemaVersion','companyId',schema===2?'channelId':'target','planGeneration','state','remainingUnresolved']);
  const actual=schema===2?roomTarget({kind:'channel',channelId:value.channelId}):roomTarget(value.target);
  if(value.schemaVersion!==schema||value.companyId!==companyId||!sameTarget(actual,target)||
    value.planGeneration!==planGeneration||!['pending','complete'].includes(String(value.state))||
    typeof value.remainingUnresolved!=='number'||!Number.isSafeInteger(value.remainingUnresolved)||
    value.remainingUnresolved<0||value.remainingUnresolved>100||value.state==='complete'&&value.remainingUnresolved!==0)
    throw new MatrixAuthorityError(503);
  return value;
}

/** Controller-only channel manager boundary; no native/member bearer is accepted. */
export function matrixCompanyChannelRoomController(config:Pick<MatrixAuthorityConfig,'issuer'>,mas:MasAuthority,rpc:Rpc,
  enabled:()=>boolean,conversationTargetsEnabled:()=>boolean=()=>false) {
  return async(request:Request,path:readonly string[]):Promise<Response>=>{
    try{
      if(!enabled())throw new CloudAuthorityError(503,'not_configured');
      const {controller,digest}=cloudControllerCredentials(request);const url=new URL(request.url);
      if(['x-atum-company','x-atum-owner','x-atum-agent'].some(name=>request.headers.has(name)))throw new MatrixAuthorityError(400);
      const assignment=await currentAssignment(config,mas,rpc,controller,digest);
      if(request.method==='POST'&&path.length===1&&path[0]==='recover-create'){
        if(url.search)throw new MatrixAuthorityError(400);
        const parsed=CompanyChannelCreateRecovery18RequestSchema.safeParse(await cloudBody(request));
        if(!parsed.success)throw new MatrixAuthorityError(400);
        const raw=await rpc('company_channel_room_reset_unknown_create_v18',{
          p_company:parsed.data.companyId,p_channel:parsed.data.channelId,
          p_attempt:parsed.data.attemptId,p_provider_absent:true,
        });
        const response=CompanyChannelCreateRecovery18ResponseSchema.safeParse(raw);
        if(!response.success)throw new MatrixAuthorityError(503);
        return cloudReply(response.data);
      }
      if(request.method==='GET'&&path.length===1&&path[0]==='assignment'){
        if(url.search)throw new MatrixAuthorityError(400);return cloudReply({...assignment.assignment,
          roomPlanVersions:ROOM_PLAN_VERSIONS});
      }
      if(request.method==='GET'&&path.length===1&&path[0]==='conversation-work'){
        if([...url.searchParams.keys()].some(key=>key!=='cursor')||url.searchParams.getAll('cursor').length>1)
          throw new MatrixAuthorityError(400);
        // Without the conversation authority there are no conversation targets to serve.
        if(!conversationTargetsEnabled())return cloudReply({schemaVersion:2,
          assignmentEpoch:assignment.assignment.assignmentEpoch,items:[],nextCursor:null});
        const cursor=decodeConversationCursor(url.searchParams.get('cursor'));
        const raw=await rpc('company_conversation_room_work_v12',{p_controller:controller,p_digest:digest,
          p_after_company:cursor?.companyId??null,p_after_conversation:cursor?.conversationId??null});
        if(!object(raw))throw new MatrixAuthorityError(503);
        try{exact(raw,['schemaVersion','assignmentEpoch','items','nextCursor']);}catch{throw new MatrixAuthorityError(503);}
        if(raw.schemaVersion!==2||raw.assignmentEpoch!==assignment.assignment.assignmentEpoch||!Array.isArray(raw.items)||
          raw.items.length>100)throw new MatrixAuthorityError(503);
        const items=raw.items.map(conversationWorkItem);
        if(new Set(items.map(item=>`${item.companyId}:${item.target.conversationId}`)).size!==items.length)
          throw new MatrixAuthorityError(503);
        return cloudReply({schemaVersion:2,assignmentEpoch:raw.assignmentEpoch,items,
          nextCursor:encodeConversationCursor(raw.nextCursor)});
      }
      if(request.method==='POST'&&path.length===1&&path[0]==='conversation'){
        if(!conversationTargetsEnabled())throw new CloudAuthorityError(503,'not_configured');
        if(url.search)throw new MatrixAuthorityError(400);const input=await cloudBody(request);
        const target=roomTarget(input.target);if(target.kind!=='conversation'||input.schemaVersion!==2||
          !UUID.test(String(input.companyId))||!generation(input.assignmentEpoch)||typeof input.operation!=='string')
          throw new MatrixAuthorityError(400);
        if(input.assignmentEpoch!==assignment.assignment.assignmentEpoch)throw new MatrixAuthorityError(403);
        const operation=input.operation==='begin_create'?'begin_create':input.operation==='bind'?'bind':undefined;
        if(input.operation==='plan')exact(input,['schemaVersion','operation','companyId','target','assignmentEpoch']);
        else if(operation){exact(input,['schemaVersion','operation','companyId','target','attemptId','planGeneration',
          'assignmentEpoch','holderId','leaseToken',...(operation==='bind'?['roomId','roomDigest']:[])]);
          if(!UUID.test(String(input.attemptId))||!generation(input.planGeneration)||!UUID.test(String(input.holderId))||
            !LEASE.test(String(input.leaseToken))||operation==='bind'&&
              (!ROOM.test(String(input.roomId))||!DIGEST.test(String(input.roomDigest))))throw new MatrixAuthorityError(400);
        }else throw new MatrixAuthorityError(400);
        const raw=await rpc('company_conversation_room_lifecycle_v12',{p_controller:controller,p_digest:digest,
          p_company:input.companyId,p_target:target,p_input:input});
        return cloudReply(conversationLifecycle(raw,String(input.companyId),target,assignment.assignment,operation));
      }
      if(request.method==='GET'&&path.length===1&&path[0]==='work'){
        if([...url.searchParams.keys()].some(key=>key!=='cursor')||url.searchParams.getAll('cursor').length>1)
          throw new MatrixAuthorityError(400);
        const cursor=decodeCursor(url.searchParams.get('cursor'));
        const raw=await rpc('company_channel_work_v11',{p_controller:controller,p_credential_digest:digest,
          p_after_rank:cursor?.rank??null,p_after_company:cursor?.companyId??null,p_after_channel:cursor?.channelId??null});
        if(!object(raw))throw new MatrixAuthorityError(503);
        exact(raw,['schemaVersion','managerAssignmentEpoch','channels','nextCursor']);
        if(raw.schemaVersion!==1||raw.managerAssignmentEpoch!==assignment.assignment.assignmentEpoch||
          !Array.isArray(raw.channels)||raw.channels.length>100)throw new MatrixAuthorityError(503);
        const items=[];let unavailable:MatrixAuthorityError|undefined;for(const item of raw.channels){
          if(!object(item))throw new MatrixAuthorityError(503);
          exact(item,['companyId','channelId','attemptId','managerAssignmentEpoch','roomState','action']);
          if(!UUID.test(String(item.companyId))||!UUID.test(String(item.channelId))||!UUID.test(String(item.attemptId))||
            item.managerAssignmentEpoch!==assignment.assignment.assignmentEpoch||
            !['not_provisioned','provisioning','reconciling','failed'].includes(String(item.roomState))||
            !['create','recover','reconcile'].includes(String(item.action)))throw new MatrixAuthorityError(503);
          let plan:PrivatePlan;
          try{
            plan=await resolvePlan(config,mas,rpc,controller,digest,String(item.companyId),String(item.channelId),assignment.assignment);
          }catch(error){
            // Work is a global scan. A channel can become temporarily unplannable
            // after the SQL page is selected (for example, identity mapping is
            // withdrawn). Preserve the other companies; the next null-cursor scan
            // will reconsider this channel after its authority becomes available.
            if(error instanceof MatrixAuthorityError&&error.status===503){unavailable=error;continue;}
            throw error;
          }
          if(plan.attemptId!==item.attemptId)throw new MatrixAuthorityError(503);
          const action=plan.state==='new'?'create':plan.state==='unknown'?'recover':plan.posting==='archived_read_only'?'archive':'reconcile';
          items.push({companyId:plan.companyId,channelId:plan.channelId,attemptId:plan.attemptId,state:plan.state,
            companyGeneration:plan.companyGeneration,channelGeneration:plan.channelGeneration,activeHumans:plan.activeHumans,
            action,...plan.roomId?{roomId:plan.roomId}:{}});}
        if(items.length===0&&raw.channels.length>0&&unavailable)throw unavailable;
        return cloudReply({schemaVersion:1,assignmentEpoch:assignment.assignment.assignmentEpoch,items,
          nextCursor:encodeCursor(raw.nextCursor)});
      }
      if(request.method==='POST'&&path.length===1&&path[0]==='plan'){
        if(url.search)throw new MatrixAuthorityError(400);const input=await cloudBody(request);
        if(input.schemaVersion===2){
          exact(input,['schemaVersion','companyId','channelId','assignmentEpoch']);
          if(!UUID.test(String(input.companyId))||!UUID.test(String(input.channelId))||!generation(input.assignmentEpoch))
            throw new MatrixAuthorityError(400);
          if(input.assignmentEpoch!==assignment.assignment.assignmentEpoch)throw new MatrixAuthorityError(403);
          const target:RoomTarget={kind:'channel',channelId:String(input.channelId)};
          const raw=await rpc('company_channel_room_plan_v11',{p_controller:controller,p_credential_digest:digest,
            p_company:input.companyId,p_channel:input.channelId,p_assignment_epoch:input.assignmentEpoch});
          return cloudReply(roomPlan(raw,2,String(input.companyId),target));
        }
        if(input.schemaVersion===3||input.schemaVersion===4||input.schemaVersion===5||input.schemaVersion===6){
          exact(input,['schemaVersion','companyId','target','assignmentEpoch']);
          if(!UUID.test(String(input.companyId))||!generation(input.assignmentEpoch))throw new MatrixAuthorityError(400);
          const target=roomTarget(input.target);
          if(target.kind==='conversation'&&!conversationTargetsEnabled())
            throw new MatrixAuthorityError(409,undefined,undefined,undefined,'unsupported_target_kind');
          if(input.assignmentEpoch!==assignment.assignment.assignmentEpoch)throw new MatrixAuthorityError(403);
          const raw=await rpc(input.schemaVersion===6?'company_room_target_plan_v15':input.schemaVersion===5?'company_room_target_plan_v14':input.schemaVersion===4?'company_room_target_plan_v13':'company_room_target_plan_v12',{p_controller:controller,p_digest:digest,
            p_company:input.companyId,p_target:target,p_epoch:input.assignmentEpoch});
          return cloudReply(roomPlan(raw,input.schemaVersion,String(input.companyId),target));
        }
        throw new MatrixAuthorityError(400);
      }
      if(request.method==='POST'&&path.length===1&&path[0]==='reconciled'){
        if(url.search)throw new MatrixAuthorityError(400);const input=await cloudBody(request);
        const schema=input.schemaVersion===2?2:input.schemaVersion===3?3:input.schemaVersion===4?4:input.schemaVersion===5?5:input.schemaVersion===6?6:null;
        if(!schema||!object(input.fence))throw new MatrixAuthorityError(400);
        const target=schema===2?roomTarget({kind:'channel',channelId:input.channelId}):roomTarget(input.target);
        if(target.kind==='conversation'&&!conversationTargetsEnabled())
          throw new MatrixAuthorityError(409,undefined,undefined,undefined,'unsupported_target_kind');
        exact(input,schema===2?['schemaVersion','companyId','channelId','planGeneration','invitedMemberRefs',
          'bannedMemberRefs','witnessedPossibleGrantUserIds','metadataRevision','policyWitness','fence']:
          ['schemaVersion','companyId','target','planGeneration','invitedMemberRefs','bannedMemberRefs',
            'witnessedPossibleGrantUserIds','metadataRevision',...(schema>=4?['avatarRevision']:[]),
            ...(schema>=5?['roomMentionUserIds']:[]),...(schema===6?['announcement','postingUserIds']:[]),'policyWitness','fence']);
        exact(input.fence,['assignmentEpoch','holderId','leaseToken']);
        if(!UUID.test(String(input.companyId))||!generation(input.planGeneration)||!generation(input.metadataRevision)||
          schema>=4&&!generation(input.avatarRevision,true)||
          !DIGEST.test(String(input.policyWitness))||!generation(input.fence.assignmentEpoch)||
          !UUID.test(String(input.fence.holderId))||!LEASE.test(String(input.fence.leaseToken)))
          throw new MatrixAuthorityError(400);
        exactStrings(input.invitedMemberRefs,MEMBER_REF,100);exactStrings(input.bannedMemberRefs,MEMBER_REF,100);
        exactStrings(input.witnessedPossibleGrantUserIds,USER,200);
        if(schema>=5)exactStrings(input.roomMentionUserIds,USER,100);
        if(schema===6) {
          if(typeof input.announcement!=='boolean')throw new MatrixAuthorityError(400);
          exactStrings(input.postingUserIds,USER,100);
        }
        if(input.fence.assignmentEpoch!==assignment.assignment.assignmentEpoch)throw new MatrixAuthorityError(403);
        const raw=schema===2?await rpc('company_channel_room_reconciled_v11',{p_controller:controller,
          p_credential_digest:digest,p_company:input.companyId,p_channel:input.channelId,p_input:input}):
          await rpc(schema===6?'company_room_target_reconciled_v15':schema===5?'company_room_target_reconciled_v14':schema===4?'company_room_target_reconciled_v13':'company_room_target_reconciled_v12',{p_controller:controller,p_digest:digest,
            p_company:input.companyId,p_target:target,p_input:input});
        return cloudReply(reconciled(raw,schema,String(input.companyId),target,Number(input.planGeneration)));
      }
      if(request.method==='POST'&&path.length===0){
        if(url.search)throw new MatrixAuthorityError(400);const input=await cloudBody(request);
        if(input.schemaVersion!==1||input.companyId===undefined||input.channelId===undefined||!UUID.test(String(input.companyId))||
          !UUID.test(String(input.channelId))||typeof input.operation!=='string')throw new MatrixAuthorityError(400);
        const companyId=String(input.companyId),channelId=String(input.channelId);
        const plan=await resolvePlan(config,mas,rpc,controller,digest,companyId,channelId,assignment.assignment);
        if(input.operation==='plan'){
          exact(input,['schemaVersion','operation','companyId','channelId']);return cloudReply(publicPlan(plan));
        }
        const base=['schemaVersion','operation','companyId','channelId','attemptId','companyGeneration','channelGeneration',
          'assignmentEpoch','holderId','leaseToken'];
        const extra=input.operation==='begin_create'?[]:input.operation==='bind'?['roomId','roomDigest']:
          input.operation==='reconciled'?['roomId','reconciledCompanyGeneration','reconciledChannelGeneration','activeHumans',
            'bannedHumanPrincipals','policyWitness']:null;
        if(!extra)throw new MatrixAuthorityError(400);exact(input,[...base,...extra]);
        if(input.attemptId!==plan.attemptId||input.companyGeneration!==plan.companyGeneration||
          input.channelGeneration!==plan.channelGeneration||input.assignmentEpoch!==plan.assignmentEpoch||
          !UUID.test(String(input.holderId))||!LEASE.test(String(input.leaseToken)))throw new MatrixAuthorityError(403);
        if(input.operation==='bind'&&(!ROOM.test(String(input.roomId))||!DIGEST.test(String(input.roomDigest))))
          throw new MatrixAuthorityError(400);
        if(input.operation==='reconciled'){
          if(!ROOM.test(String(input.roomId))||input.roomId!==plan.roomId||input.reconciledCompanyGeneration!==plan.companyGeneration||
            input.reconciledChannelGeneration!==plan.channelGeneration||!DIGEST.test(String(input.policyWitness))||
            JSON.stringify(input.activeHumans)!==JSON.stringify(plan.activeHumans)||
            JSON.stringify(input.bannedHumanPrincipals)!==JSON.stringify(plan.excludedHumans.map(item=>item.principal)))
            throw new MatrixAuthorityError(403);
        }
        const operation=input.operation==='begin_create'?'begin-create':input.operation;
        const result=await rpc('company_channel_room_lifecycle_v11',{p_controller:controller,p_credential_digest:digest,
          p_company:companyId,p_channel:channelId,p_input:{operation,attemptId:plan.attemptId,
            authorityGeneration:plan.companyGeneration,channelGeneration:plan.channelGeneration,
            managerAssignmentEpoch:plan.assignmentEpoch,holderId:input.holderId,leaseToken:input.leaseToken,
            ...(input.operation==='bind'?{roomId:input.roomId,roomDigest:input.roomDigest}:{}),
            ...(input.operation==='reconciled'?{roomId:input.roomId,memberPrincipals:plan.activeHumans.map(item=>item.principal),
              excludedPrincipals:plan.excludedHumans.map(item=>item.principal),channelState:plan.raw.channelState,
              policyWitness:input.policyWitness}:{})}});
        if(input.operation==='begin_create'){
          if(!object(result))throw new MatrixAuthorityError(503);
          exact(result,['schemaVersion','attemptId','createAllowed']);
          if(result.schemaVersion!==1||result.attemptId!==plan.attemptId||typeof result.createAllowed!=='boolean')
            throw new MatrixAuthorityError(503);
        }
        const fresh=await resolvePlan(config,mas,rpc,controller,digest,companyId,channelId,assignment.assignment);
        const response={schemaVersion:1,operation:input.operation,attemptId:fresh.attemptId,state:fresh.state,
          companyGeneration:fresh.companyGeneration,channelGeneration:fresh.channelGeneration,
          assignmentEpoch:fresh.assignmentEpoch,roomId:fresh.roomId,posting:fresh.posting,
          ...(input.operation==='begin_create'?{createAllowed:object(result)&&result.createAllowed===true}:{})};
        return cloudReply(response);
      }
      if(request.method!=='POST'||path.length!==2||!UUID.test(path[0]??'')||
        !['lease','session','custody'].includes(path[1]??'')||url.search)throw new MatrixAuthorityError(400);
      const executor=path[0]!,resource=path[1]!,input=await cloudBody(request);
      if(executor!==assignment.assignment.executorId||input.schemaVersion!==1||typeof input.operation!=='string')
        throw new MatrixAuthorityError(403);
      if(resource==='lease'){
        const acquire=input.operation==='acquire';exact(input,acquire?['schemaVersion','operation','assignmentEpoch','holderId']:
          ['schemaVersion','operation','assignmentEpoch','holderId','leaseToken']);
        if(!['acquire','renew','release'].includes(input.operation)||!generation(input.assignmentEpoch)||
          !UUID.test(String(input.holderId))||!acquire&&!LEASE.test(String(input.leaseToken)))throw new MatrixAuthorityError(400);
        if(input.assignmentEpoch!==assignment.assignment.assignmentEpoch)throw new MatrixAuthorityError(403);
        const raw=await rpc('company_channel_manager_controller',{p_controller:controller,p_credential_digest:digest,p_executor:executor,
          p_input:{operation:`lease-${input.operation}`,assignmentEpoch:input.assignmentEpoch,holderId:input.holderId,
            ...(acquire?{}:{leaseToken:input.leaseToken})}});
        if(!object(raw)||raw.schemaVersion!==1||typeof raw.held!=='boolean'||raw.assignmentEpoch!==input.assignmentEpoch)
          throw new MatrixAuthorityError(503);
        exact(raw,raw.held?['schemaVersion','held','executorId','holderId','leaseToken','leaseGeneration','assignmentEpoch',
          'acquiredAt','expiresAt']:['schemaVersion','held','assignmentEpoch']);
        if(raw.held&&(!UUID.test(String(raw.executorId))||raw.executorId!==executor||!UUID.test(String(raw.holderId))||
          raw.holderId!==input.holderId||!LEASE.test(String(raw.leaseToken))||!generation(raw.leaseGeneration)||
          !generation(raw.acquiredAt,true)||!generation(raw.expiresAt,true)||Number(raw.expiresAt)<=Date.now()))
          throw new MatrixAuthorityError(503);
        return raw.held?cloudReply({schemaVersion:1,state:'held',assignmentEpoch:raw.assignmentEpoch,executorId:raw.executorId,
          holderId:raw.holderId,leaseToken:raw.leaseToken,leaseGeneration:raw.leaseGeneration,expiresAtMs:raw.expiresAt}):
          cloudReply({schemaVersion:1,state:'free',assignmentEpoch:raw.assignmentEpoch});
      }
      if(resource==='custody'){
        const put=input.operation==='put';exact(input,put?['schemaVersion','operation','assignmentEpoch','holderId','leaseToken','storeGeneration','sealedCiphertext']:
          ['schemaVersion','operation','assignmentEpoch','holderId','leaseToken','storeGeneration']);
        if(!['get','put'].includes(input.operation)||!generation(input.assignmentEpoch)||!generation(input.storeGeneration)||
          !UUID.test(String(input.holderId))||
          !LEASE.test(String(input.leaseToken))||put&&!SEALED.test(String(input.sealedCiphertext)))throw new MatrixAuthorityError(400);
        if(input.assignmentEpoch!==assignment.assignment.assignmentEpoch||
          input.storeGeneration!==assignment.assignment.storeGeneration)throw new MatrixAuthorityError(403);
        const raw=await rpc('company_channel_manager_controller',{p_controller:controller,p_credential_digest:digest,p_executor:executor,
          p_input:{operation:`custody-${input.operation}`,assignmentEpoch:input.assignmentEpoch,holderId:input.holderId,
            leaseToken:input.leaseToken,storeGeneration:input.storeGeneration,
            ...(put?{expectedGeneration:assignment.assignment.custodyGeneration,sealed:input.sealedCiphertext}:{})}});
        if(!object(raw))throw new MatrixAuthorityError(503);
        exact(raw,['schemaVersion','executorId','assignmentEpoch','storeGeneration','generation','sealed']);
        if(!object(raw)||raw.schemaVersion!==1||raw.assignmentEpoch!==input.assignmentEpoch||raw.storeGeneration!==input.storeGeneration||
          raw.executorId!==executor||!generation(raw.generation,true)||Number(raw.generation)===0&&raw.sealed!==null||
          Number(raw.generation)>0&&(!SEALED.test(String(raw.sealed))||put&&raw.sealed!==input.sealedCiphertext))
          throw new MatrixAuthorityError(503);
        return Number(raw.generation)===0?cloudReply({schemaVersion:1,state:'empty',assignmentEpoch:raw.assignmentEpoch,
          storeGeneration:raw.storeGeneration,custodyGeneration:0}):cloudReply({schemaVersion:1,state:'published',
          assignmentEpoch:raw.assignmentEpoch,storeGeneration:raw.storeGeneration,custodyGeneration:raw.generation,
          sealedCiphertext:raw.sealed});
      }
      exact(input,['schemaVersion','operation','assignmentEpoch','holderId','leaseToken','storeGeneration']);
      if(!['create','rotate'].includes(input.operation)||!generation(input.assignmentEpoch)||!generation(input.storeGeneration)||
        !UUID.test(String(input.holderId))||
        !LEASE.test(String(input.leaseToken)))throw new MatrixAuthorityError(400);
      if(input.assignmentEpoch!==assignment.assignment.assignmentEpoch||
        input.storeGeneration!==assignment.assignment.storeGeneration)throw new MatrixAuthorityError(403);
      const held={holderId:input.holderId,leaseToken:input.leaseToken,assignmentEpoch:input.assignmentEpoch,
        storeGeneration:input.storeGeneration};
      const rotate=input.operation==='rotate';
      const retain=(operationId:string,sessionId:string,stale:boolean)=>rpc('company_channel_manager_session_retain',{
        p_controller:controller,p_credential_digest:digest,p_executor:executor,
        p_input:{schemaVersion:1,operationId,sessionId,stale}});
      const sessionBegin=()=>rpc('company_channel_manager_controller',{p_controller:controller,p_credential_digest:digest,
        p_executor:executor,p_input:{operation:'session-begin',action:input.operation,...held}});
      let begun=await sessionBegin();
      // A rotate whose request died before its outcome stays pending and blocks every
      // later begin. Take over only one older than any live request (SQL decides).
      if(rotate&&object(begun)&&begun.providerAllowed===false&&begun.action==='rotate'&&
        typeof begun.sessionOperationId==='string'&&UUID.test(begun.sessionOperationId)&&
        typeof begun._sessionId==='string'&&/^[A-Za-z0-9]{1,255}$/.test(begun._sessionId)&&
        isRetained(await retain(begun.sessionOperationId,begun._sessionId,true)))begun=await sessionBegin();
      if(!object(begun))throw new MatrixAuthorityError(503);
      exact(begun,['schemaVersion','sessionOperationId','action','providerAllowed','manager','_issuer','_masUser','_sessionId']);
      const begunBinding=privateAssignment({schemaVersion:begun.schemaVersion,manager:begun.manager,_issuer:begun._issuer,
        _masUser:begun._masUser,_sessionId:begun._sessionId},config.issuer);
      if(typeof begun.sessionOperationId!=='string'||!UUID.test(begun.sessionOperationId)||begun.action!==input.operation||
        begun.providerAllowed!==true||begunBinding.assignment.executorId!==assignment.assignment.executorId||
        begunBinding.assignment.assignmentEpoch!==assignment.assignment.assignmentEpoch||
        begunBinding.assignment.storeGeneration!==assignment.assignment.storeGeneration||
        begunBinding.sessionId!==assignment.sessionId||rotate&&!assignment.sessionId)throw new MatrixAuthorityError(503);
      const operationId=begun.sessionOperationId;
      const keep=(code:SessionOutcomeCode)=>keepSessionAfterRotation('company-channel-manager',code,operationId,
        ()=>retain(operationId,assignment.sessionId!,false));
      const abandon=async(session:string|null,expiresAt?:number)=>{
        await rpc('company_channel_manager_controller',{p_controller:controller,p_credential_digest:digest,p_executor:executor,
          p_input:{operation:'session-abandon',operationId:begun.sessionOperationId,sessionId:session,
            expiresAt:expiresAt!==undefined&&Number.isFinite(expiresAt)?new Date(expiresAt).toISOString():null}}).catch(()=>{});
        if(!session)return;
        try{await mas.session('revoke',{sessionId:session});}catch{return;}
        await rpc('company_channel_manager_controller',{p_controller:controller,p_credential_digest:digest,p_executor:executor,
          p_input:{operation:'session-revoked',sessionId:session}}).catch(()=>{});
      };
      const action=input.operation as 'create'|'rotate';
      let provider:unknown;try{provider=await mas.session(action,{
        issuer:assignment.issuer,masUser:assignment.masUser,executorId:executor,userId:assignment.assignment.managerUserId,
        deviceId:assignment.assignment.deviceId,operationId:begun.sessionOperationId,...assignment.sessionId?{sessionId:assignment.sessionId}:{}});}catch(error){
        await (rotate?keep(`provider_${unavailableReasonOf(error)}`):abandon(null));
        throw new MatrixAuthorityError(503);}
      const data=object(provider)&&object(provider.data)?provider.data:null;const attrs=data&&object(data.attributes)?data.attributes:null;
      const session=data?.id,expiresAt=typeof attrs?.expires_at==='string'?Date.parse(attrs.expires_at):NaN;
      const known=typeof session==='string'&&/^[A-Za-z0-9]{1,255}$/.test(session)?session:null;
      let stage:SessionOutcomeCode='provider_response_invalid';let withdrawn=false;
      try{
        if(typeof session!=='string'||!/^[A-Za-z0-9]{1,255}$/.test(session)||
          action==='rotate'&&session!==assignment.sessionId||typeof attrs?.access_token!=='string'||
          attrs.access_token.length<32||attrs.access_token.length>8192||/[\r\n\0]/.test(attrs.access_token)||
          !Number.isSafeInteger(expiresAt)||expiresAt<=Date.now()||
          expiresAt>Date.now()+3_605_000)throw new MatrixAuthorityError(503);
        stage='authority_changed';
        // A 403 from the fresh check is a known post-issuance withdrawal (MAS locked/deactivated
        // the identity, or SQL denied the assignment): revoke the exact session. A fence that
        // moved while the identity stays authorised, or a transport failure, keeps it.
        const after=await currentAssignment(config,mas,rpc,controller,digest).catch((error:unknown)=>{
          withdrawn=error instanceof MatrixAuthorityError&&error.status===403;throw error;});
        if(after.assignment.executorId!==assignment.assignment.executorId||
          after.assignment.assignmentEpoch!==assignment.assignment.assignmentEpoch||
          after.assignment.storeGeneration!==assignment.assignment.storeGeneration)throw new MatrixAuthorityError(403);
        stage='commit_refused';
        const committed=await rpc('company_channel_manager_controller',{p_controller:controller,p_credential_digest:digest,p_executor:executor,
          p_input:{operation:'session-commit',operationId:begun.sessionOperationId,sessionId:session,
            expiresAt:new Date(expiresAt).toISOString(),...held}});
        if(!object(committed))throw new MatrixAuthorityError(503);
        exact(committed,['schemaVersion','committed','sessionState']);
        if(committed.schemaVersion!==1||committed.committed!==true||committed.sessionState!=='active')
          throw new MatrixAuthorityError(503);
      }catch(error){
        // A rotate never names a new session: keep it unless its authority was proven withdrawn.
        await (rotate&&!withdrawn?keep(stage):abandon(known,Number.isSafeInteger(expiresAt)?expiresAt:undefined));throw error;}
      return cloudReply({schemaVersion:1,state:'active',assignmentEpoch:assignment.assignment.assignmentEpoch,
        storeGeneration:assignment.assignment.storeGeneration,accessToken:attrs.access_token,expiresAtMs:expiresAt});
    }catch(error){return failure(error);}
  };
}
