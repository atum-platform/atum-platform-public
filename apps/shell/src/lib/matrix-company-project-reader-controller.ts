import { randomBytes } from 'node:crypto';
import { MatrixAuthorityError, type MasAuthority, type MatrixAuthorityConfig, type Rpc } from './matrix-authority.ts';
import { CloudAuthorityError, credentialDigest } from './cloud-execution-authority.ts';
import { unavailableReasonOf } from './matrix-503-log.ts';
import { isRetained, keepSessionAfterRotation, type SessionOutcomeCode } from './session-rotation-keep.ts';
import { cloudBody, cloudFailure, cloudReply } from './matrix-cloud-domain.ts';
import { cloudControllerCredentials } from './matrix-cloud-controller.ts';
import { chatViewSessions } from './chat-view-session.ts';
import { readProjectSourceCheckpoint, type ProjectSourceCheckpointReader } from './company-project-source-checkpoint.ts';
import {
  CompanyProjectBrainCheckpointRequestV41Schema,
  CompanyProjectBrainFileGrantRequestV41Schema,
  CompanyProjectBrainReceiptV4Schema,
  CompanyProjectBrainSnapshotRequestV41Schema,
  CompanyProjectBrainSummaryCommitV4Schema,
} from '@atum/protocol/company-project-brain';

const UUID=/^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/;
const USER=/^@[!-9;-~]{1,255}:[!-~]{1,255}$/;
const ROOM=/^![!-9;-~]{1,255}:[!-~]{1,255}$/;
const EVENT=/^\$[!-~]{1,511}$/;
const LEASE=/^[A-Za-z0-9_-]{32,512}$/;
const SEALED=/^[A-Za-z0-9_-]{64,8192}$/;
const MAS_USER=/^[A-Za-z0-9]{1,64}$/;
const CURSOR=/^[A-Za-z0-9_-]{1,512}$/;
const DIGEST=/^[a-f0-9]{64}$/;
const CONTENT_TYPE=/^[A-Za-z0-9!#$&^_.+-]{1,64}\/[A-Za-z0-9!#$&^_.+-]{1,63}$/;
const GAP=new Set(['assignment_unavailable','lease_contention','roster_unresolved','backfill_pending',
  'history_gap','join_changed','file_unavailable','receipt_pending','reader_unavailable']);
const BRIEF_GAP=new Set([...GAP,'file_content_not_extractable']);
const BRIEF_SECTION=new Set(['recent_update','decision','commitment','blocker','file_note']);
const object=(value:unknown):value is Record<string,unknown> =>
  Boolean(value && typeof value==='object' && !Array.isArray(value));
const generation=(value:unknown,zero=false):value is number =>
  typeof value==='number' && Number.isSafeInteger(value) && value>=(zero?0:1);
function exact(value:Record<string,unknown>,keys:readonly string[]) {
  if(Object.keys(value).sort().join(',')!==[...keys].sort().join(','))throw new MatrixAuthorityError(400);
}
function failure(error:unknown):Response {
  if(error instanceof CloudAuthorityError)return cloudFailure(error, true);
  const status=error instanceof MatrixAuthorityError ? error.status : 503;
  const normalized=[400,403,404,409,429,503].includes(status)?status:503;
  const errcode=normalized===400?'matrix_invalid':normalized===403?'matrix_denied':normalized===404?'matrix_not_found':
    normalized===409?'matrix_conflict':normalized===429?'matrix_limit':'matrix_unavailable';
  const response=cloudReply({errcode,reason:errcode.slice(7),
    ...(normalized===503?{details:{reason:unavailableReasonOf(error)}}:{})},normalized);
  if(normalized===429)response.headers.set('Retry-After',String(Math.min(86400,Math.max(1,
    error instanceof MatrixAuthorityError && error.retryAfterSeconds!==undefined?error.retryAfterSeconds:3600))));
  return response;
}

interface ReaderAssignment {
  schemaVersion:2;executorId:string;readerPrincipal:string;readerUserId:string;deviceId:string;
  assignmentEpoch:number;storeGeneration:number;custodyGeneration:number;
  sessionState:'absent'|'active'|'recovery_needed';trustState:'pending'|'active'|'recovery_needed';
  role:'shared_project_source_reader';capabilityProfile:'team_space_project_sources_only';
}
interface PrivateReader {assignment:ReaderAssignment;companyId:string;projectId:string;
  issuer:string;masUser:string;sessionId:string|null}
function readerAssignment(value:unknown):ReaderAssignment {
  if(!object(value))throw new MatrixAuthorityError(503);
  exact(value,['schemaVersion','executorId','readerPrincipal','readerUserId','deviceId','assignmentEpoch',
    'storeGeneration','custodyGeneration','sessionState','trustState','role','capabilityProfile']);
  if(value.schemaVersion!==2||!UUID.test(String(value.executorId))||!UUID.test(String(value.readerPrincipal))||
    !USER.test(String(value.readerUserId))||typeof value.deviceId!=='string'||!/^[A-Z0-9_-]{1,128}$/.test(value.deviceId)||
    !generation(value.assignmentEpoch)||!generation(value.storeGeneration)||!generation(value.custodyGeneration,true)||
    !['absent','active','recovery_needed'].includes(String(value.sessionState))||
    !['pending','active','recovery_needed'].includes(String(value.trustState))||
    value.role!=='shared_project_source_reader'||value.capabilityProfile!=='team_space_project_sources_only'||
    value.trustState==='active'&&(value.sessionState!=='active'||Number(value.custodyGeneration)===0))
    throw new MatrixAuthorityError(503);
  return value as unknown as ReaderAssignment;
}
function privateReader(value:unknown,issuer:string):PrivateReader {
  if(!object(value))throw new MatrixAuthorityError(503);
  exact(value,['schemaVersion','reader','companyId','projectId','_issuer','_masUser','_sessionId']);
  if(value.schemaVersion!==2||!UUID.test(String(value.companyId))||!UUID.test(String(value.projectId))||
    value._issuer!==issuer||!MAS_USER.test(String(value._masUser))||
    value._sessionId!==null&&(typeof value._sessionId!=='string'||!/^[A-Za-z0-9]{1,255}$/.test(value._sessionId)))
    throw new MatrixAuthorityError(503);
  return {assignment:readerAssignment(value.reader),companyId:String(value.companyId),projectId:String(value.projectId),
    issuer:String(value._issuer),masUser:String(value._masUser),sessionId:value._sessionId as string|null};
}
async function verifyReaderMas(config:Pick<MatrixAuthorityConfig,'issuer'>,mas:MasAuthority,binding:PrivateReader) {
  if(!mas.userMatrixId)throw new MatrixAuthorityError(503);
  const identity={issuer:binding.issuer,masUser:binding.masUser};
  const status=await mas.userStatus(identity);
  if(status==='locked'||status==='deactivated')throw new MatrixAuthorityError(403);
  if(status!=='active'||await mas.userMatrixId(identity)!==binding.assignment.readerUserId)
    throw new MatrixAuthorityError(503);
  if(binding.issuer!==config.issuer)throw new MatrixAuthorityError(503);
}
async function currentReader(config:Pick<MatrixAuthorityConfig,'issuer'>,mas:MasAuthority,rpc:Rpc,
  controller:string,digest:string,executor:string):Promise<PrivateReader> {
  const binding=privateReader(await rpc('company_project_reader_controller',{
    p_controller:controller,p_credential_digest:digest,p_executor:executor,p_input:{operation:'plan'},
  }),config.issuer);
  await verifyReaderMas(config,mas,binding);
  return binding;
}

function fileRef(value:unknown,companyId:string,channelId:string) {
  if(!object(value))throw new MatrixAuthorityError(503);
  exact(value,['v','company_id','channel_id','file_id','revision','name','content_type','size','sha256']);
  if(value.v!==1||value.company_id!==companyId||value.channel_id!==channelId||!UUID.test(String(value.file_id))||
    value.revision!==1||typeof value.name!=='string'||[...value.name].length<1||[...value.name].length>255||
    value.name.trim().length<1||/[\u0000-\u001F\u007F]/.test(value.name)||typeof value.content_type!=='string'||
    !CONTENT_TYPE.test(value.content_type)||!generation(value.size,true)||Number(value.size)>20*1024*1024||
    typeof value.sha256!=='string'||!DIGEST.test(value.sha256))throw new MatrixAuthorityError(503);
  return value;
}
function driveOrigin(value:string|undefined):string {
  if(!value)throw new MatrixAuthorityError(503);
  let url:URL;try{url=new URL(value);}catch{throw new MatrixAuthorityError(503);}
  if(url.protocol!=='https:'||url.username||url.password||url.pathname!=='/'||url.search||url.hash)
    throw new MatrixAuthorityError(503);
  return url.origin;
}
function workSource(value:unknown,companyId:string) {
  if(!object(value)||!UUID.test(String(value.sourceId))||!UUID.test(String(value.channelId)))
    throw new MatrixAuthorityError(503);
  if(value.kind==='channel'){
    const ready=value.roomState==='ready';
    exact(value,ready?['sourceId','kind','channelId','roomState','membershipState','roomId']:
      ['sourceId','kind','channelId','roomState','membershipState']);
    if(!['ready','unresolved'].includes(String(value.roomState))||
      !['pending','ready','remove'].includes(String(value.membershipState))||ready!==ROOM.test(String(value.roomId??'')))
      throw new MatrixAuthorityError(503);
    return value;
  }
  if(value.kind!=='company_file')throw new MatrixAuthorityError(503);
  exact(value,['sourceId','kind','channelId','file','state']);
  if(!['ready','unavailable'].includes(String(value.state)))throw new MatrixAuthorityError(503);
  fileRef(value.file,companyId,String(value.channelId));return value;
}
function privateWorkItem(value:unknown,issuer:string) {
  if(!object(value))throw new MatrixAuthorityError(503);
  exact(value,['companyId','projectId','authorityGeneration','sourceGeneration','assignment','sources',
    '_issuer','_masUser','_sessionId']);
  const binding=privateReader({schemaVersion:2,reader:value.assignment,companyId:value.companyId,projectId:value.projectId,
    _issuer:value._issuer,_masUser:value._masUser,_sessionId:value._sessionId},issuer);
  if(!generation(value.authorityGeneration)||!generation(value.sourceGeneration)||!Array.isArray(value.sources)||
    value.sources.length<1||value.sources.length>2)throw new MatrixAuthorityError(503);
  const sources=value.sources.map(item=>workSource(item,binding.companyId));
  if(new Set(sources.map(item=>String(item.kind))).size!==sources.length)throw new MatrixAuthorityError(503);
  return {binding,public:{companyId:binding.companyId,projectId:binding.projectId,
    authorityGeneration:Number(value.authorityGeneration),sourceGeneration:Number(value.sourceGeneration),
    assignment:binding.assignment,sources}};
}

interface ReaderMember {executorId:string;readerPrincipal:string;readerUserId:string;assignmentEpoch:number}
function readerMembers(value:unknown):ReaderMember[] {
  if(!Array.isArray(value)||value.length>100)throw new MatrixAuthorityError(503);
  const items=value.map(item=>{
    if(!object(item))throw new MatrixAuthorityError(503);
    exact(item,['executorId','readerPrincipal','readerUserId','assignmentEpoch']);
    if(!UUID.test(String(item.executorId))||!UUID.test(String(item.readerPrincipal))||
      !USER.test(String(item.readerUserId))||!generation(item.assignmentEpoch))throw new MatrixAuthorityError(503);
    return item as unknown as ReaderMember;
  });
  if(new Set(items.map(item=>item.executorId)).size!==items.length||
    new Set(items.map(item=>item.readerPrincipal)).size!==items.length||
    new Set(items.map(item=>item.readerUserId)).size!==items.length||
    items.some((item,index)=>index>0&&item.readerPrincipal<=items[index-1]!.readerPrincipal))
    throw new MatrixAuthorityError(503);
  return items;
}
function membershipPlan(value:unknown) {
  if(!object(value))throw new MatrixAuthorityError(503);
  exact(value,['companyId','channelId','roomId','companyGeneration','channelGeneration','desiredReaders',
    'excludedReaders','needsReconcile']);
  if(!UUID.test(String(value.companyId))||!UUID.test(String(value.channelId))||!ROOM.test(String(value.roomId))||
    !generation(value.companyGeneration)||!generation(value.channelGeneration)||typeof value.needsReconcile!=='boolean')
    throw new MatrixAuthorityError(503);
  const desiredReaders=readerMembers(value.desiredReaders),excludedReaders=readerMembers(value.excludedReaders);
  if(desiredReaders.some(item=>excludedReaders.some(excluded=>excluded.executorId===item.executorId)))
    throw new MatrixAuthorityError(503);
  return {companyId:String(value.companyId),channelId:String(value.channelId),roomId:String(value.roomId),
    companyGeneration:Number(value.companyGeneration),channelGeneration:Number(value.channelGeneration),
    desiredReaders,excludedReaders,needsReconcile:value.needsReconcile};
}

function decodeCursor(value:string|null,kind:'reader'|'membership') {
  if(value===null)return null;if(!CURSOR.test(value))throw new MatrixAuthorityError(400);
  try{const parsed=JSON.parse(Buffer.from(value,'base64url').toString('utf8'));
    if(!object(parsed))throw Error();
    exact(parsed,kind==='reader'?['companyId','projectId']:['companyId','channelId']);
    if(!UUID.test(String(parsed.companyId))||!UUID.test(String(parsed[kind==='reader'?'projectId':'channelId'])))throw Error();
    return parsed;
  }catch(error){if(error instanceof MatrixAuthorityError)throw error;throw new MatrixAuthorityError(400);}
}
function encodeCursor(value:unknown,kind:'reader'|'membership'):string|null {
  if(value===null)return null;if(!object(value))throw new MatrixAuthorityError(503);
  exact(value,kind==='reader'?['companyId','projectId']:['companyId','channelId']);
  if(!UUID.test(String(value.companyId))||!UUID.test(String(value[kind==='reader'?'projectId':'channelId'])))
    throw new MatrixAuthorityError(503);
  const encoded=Buffer.from(JSON.stringify(value)).toString('base64url');
  if(!CURSOR.test(encoded))throw new MatrixAuthorityError(503);return encoded;
}

function receiptInput(input:Record<string,unknown>,binding:PrivateReader) {
  const common=['schemaVersion','operation','companyId','projectId','sourceId','kind','authorityGeneration',
    'sourceGeneration','assignmentEpoch','holderId','leaseToken','state','observedAt'];
  if(input.schemaVersion!==2||input.operation!=='commit'||input.companyId!==binding.companyId||
    input.projectId!==binding.projectId||!UUID.test(String(input.sourceId))||!['channel','company_file'].includes(String(input.kind))||
    !generation(input.authorityGeneration)||!generation(input.sourceGeneration)||
    input.assignmentEpoch!==binding.assignment.assignmentEpoch||!UUID.test(String(input.holderId))||
    !LEASE.test(String(input.leaseToken))||!['live','paused','attention'].includes(String(input.state))||
    typeof input.observedAt!=='string'||input.observedAt.length>64||!Number.isFinite(Date.parse(input.observedAt)))
    throw new MatrixAuthorityError(400);
  if(input.state!=='live'){
    exact(input,[...common,'gapCode']);if(typeof input.gapCode!=='string'||!GAP.has(input.gapCode))throw new MatrixAuthorityError(400);
  }else if(input.kind==='channel'){
    exact(input,[...common,'roomId','throughEventId','policyWitness']);
    if(!ROOM.test(String(input.roomId))||!EVENT.test(String(input.throughEventId))||!DIGEST.test(String(input.policyWitness)))
      throw new MatrixAuthorityError(400);
  }else{
    exact(input,[...common,'file']);
    // SQL owns source→channel binding; the shell validates the closed file-ref shape and company.
    fileRef(input.file,binding.companyId,String((input.file as Record<string,unknown>).channel_id));
  }
  return input;
}

function requestValue<T>(schema:{safeParse(value:unknown):{success:boolean;data?:T}},value:unknown):T {
  const result=schema.safeParse(value);
  if(!result.success)throw new MatrixAuthorityError(400);
  return result.data as T;
}
function timestamp(value:unknown):value is string {
  return typeof value==='string'&&value.length>=20&&value.length<=64&&Number.isFinite(Date.parse(value));
}
function briefInputFileRef(value:unknown,companyId:string,channelId:string) {
  try{return fileRef(value,companyId,channelId);}catch{throw new MatrixAuthorityError(400);}
}
function briefCommitInput(input:Record<string,unknown>,binding:PrivateReader) {
  exact(input,['schemaVersion','operation','companyId','projectId','authorityGeneration','sourceGeneration',
    'assignmentEpoch','holderId','leaseToken','observations','items','gaps','observedAt']);
  if(input.schemaVersion!==3||input.operation!=='commit_brief'||input.companyId!==binding.companyId||
    input.projectId!==binding.projectId||!generation(input.authorityGeneration)||!generation(input.sourceGeneration)||
    input.assignmentEpoch!==binding.assignment.assignmentEpoch||!UUID.test(String(input.holderId))||
    !LEASE.test(String(input.leaseToken))||!Array.isArray(input.observations)||input.observations.length<1||
    input.observations.length>2||!Array.isArray(input.items)||input.items.length>40||
    !Array.isArray(input.gaps)||input.gaps.length>10||!timestamp(input.observedAt))throw new MatrixAuthorityError(400);
  const sources=new Set<string>();
  for(const observation of input.observations){
    if(!object(observation)||!UUID.test(String(observation.sourceId))||!timestamp(observation.observedAt))
      throw new MatrixAuthorityError(400);
    if(observation.kind==='channel'){
      exact(observation,['kind','sourceId','roomId','throughEventId','policyWitness','observedAt']);
      if(!ROOM.test(String(observation.roomId))||!EVENT.test(String(observation.throughEventId))||
        !DIGEST.test(String(observation.policyWitness)))throw new MatrixAuthorityError(400);
    }else if(observation.kind==='company_file'){
      exact(observation,['kind','sourceId','file','observedAt']);
      if(!object(observation.file))throw new MatrixAuthorityError(400);
      briefInputFileRef(observation.file,binding.companyId,String(observation.file.channel_id));
    }else throw new MatrixAuthorityError(400);
    sources.add(String(observation.sourceId));
  }
  if(sources.size!==input.observations.length)throw new MatrixAuthorityError(400);
  const itemIds=new Set<string>();const sectionCounts=new Map<string,number>();
  for(const item of input.items){
    if(!object(item))throw new MatrixAuthorityError(400);
    exact(item,['itemId','section','excerpt','citation']);
    if(!DIGEST.test(String(item.itemId))||!BRIEF_SECTION.has(String(item.section))||
      typeof item.excerpt!=='string'||[...item.excerpt].length<1||[...item.excerpt].length>500||
      !object(item.citation))throw new MatrixAuthorityError(400);
    const citation=item.citation;
    if(!UUID.test(String(citation.sourceId))||!UUID.test(String(citation.channelId))||
      !sources.has(String(citation.sourceId)))throw new MatrixAuthorityError(400);
    if(citation.kind==='channel'){
      exact(citation,citation.revisionEventId===undefined?
        ['kind','sourceId','channelId','eventId','at']:
        ['kind','sourceId','channelId','eventId','revisionEventId','at']);
      if(item.section==='file_note'||!EVENT.test(String(citation.eventId))||
        citation.revisionEventId!==undefined&&!EVENT.test(String(citation.revisionEventId))||!timestamp(citation.at))
        throw new MatrixAuthorityError(400);
    }else if(citation.kind==='company_file'){
      exact(citation,['kind','sourceId','channelId','file']);
      if(item.section!=='file_note'||!object(citation.file))throw new MatrixAuthorityError(400);
      briefInputFileRef(citation.file,binding.companyId,String(citation.channelId));
    }else throw new MatrixAuthorityError(400);
    itemIds.add(String(item.itemId));sectionCounts.set(String(item.section),(sectionCounts.get(String(item.section))??0)+1);
  }
  if(itemIds.size!==input.items.length||Number(sectionCounts.get('recent_update')??0)>10||
    Number(sectionCounts.get('decision')??0)>10||Number(sectionCounts.get('commitment')??0)>10||
    Number(sectionCounts.get('blocker')??0)>9||Number(sectionCounts.get('file_note')??0)>1)
    throw new MatrixAuthorityError(400);
  const gaps=new Set<string>();
  for(const gap of input.gaps){
    if(!object(gap))throw new MatrixAuthorityError(400);exact(gap,['code']);
    if(typeof gap.code!=='string'||!BRIEF_GAP.has(gap.code))throw new MatrixAuthorityError(400);gaps.add(gap.code);
  }
  if(gaps.size!==input.gaps.length)throw new MatrixAuthorityError(400);
  return input;
}

/** Controller-only project reader boundary; no native/member bearer is accepted. */
export function matrixCompanyProjectReaderController(config:Pick<MatrixAuthorityConfig,'issuer'>,mas:MasAuthority,rpc:Rpc,
  configuration:{enabled():boolean;briefEnabled():boolean;driveServerUrl?():string|undefined;
    homeserverUrl?():string|undefined;
    checkpointReader?:ProjectSourceCheckpointReader}) {
  return async(request:Request,path:readonly string[]):Promise<Response>=>{
    try{
      if(!configuration.enabled())throw new CloudAuthorityError(503,'not_configured');
      const {controller,digest}=cloudControllerCredentials(request);const url=new URL(request.url);
      if(['x-atum-company','x-atum-owner','x-atum-agent'].some(name=>request.headers.has(name)))
        throw new MatrixAuthorityError(400);
      const brainVersion=request.headers.get('x-atum-company-project-brain');
      if(brainVersion!==null&&brainVersion!=='4'&&brainVersion!=='4.1')throw new MatrixAuthorityError(400);
      if(brainVersion!==null){
        const negotiated=await negotiatedV4(request,path,url,brainVersion,controller,digest,config,mas,rpc,configuration);
        if(negotiated)return negotiated;
      }
      if(request.method==='GET'&&path.length===1&&path[0]==='work'){
        if([...url.searchParams.keys()].some(key=>key!=='cursor')||url.searchParams.getAll('cursor').length>1)
          throw new MatrixAuthorityError(400);
        const cursor=decodeCursor(url.searchParams.get('cursor'),'reader');
        const raw=await rpc('company_project_reader_work',{p_controller:controller,p_credential_digest:digest,
          p_after_company:cursor?.companyId??null,p_after_project:cursor?.projectId??null});
        if(!object(raw))throw new MatrixAuthorityError(503);exact(raw,['schemaVersion','readers','nextCursor']);
        if(raw.schemaVersion!==2||!Array.isArray(raw.readers)||raw.readers.length>100)throw new MatrixAuthorityError(503);
        const items=[];for(const value of raw.readers){const item=privateWorkItem(value,config.issuer);
          await verifyReaderMas(config,mas,item.binding);items.push(item.public);}
        return cloudReply({schemaVersion:2,items,nextCursor:encodeCursor(raw.nextCursor,'reader')});
      }
      if(request.method==='GET'&&path.length===1&&path[0]==='membership-work'){
        if([...url.searchParams.keys()].some(key=>key!=='cursor')||url.searchParams.getAll('cursor').length>1)
          throw new MatrixAuthorityError(400);
        const cursor=decodeCursor(url.searchParams.get('cursor'),'membership');
        const raw=await rpc('company_project_reader_membership_work',{p_controller:controller,p_credential_digest:digest,
          p_after_company:cursor?.companyId??null,p_after_channel:cursor?.channelId??null});
        if(!object(raw))throw new MatrixAuthorityError(503);exact(raw,['schemaVersion','memberships','nextCursor']);
        if(raw.schemaVersion!==2||!Array.isArray(raw.memberships)||raw.memberships.length>100)throw new MatrixAuthorityError(503);
        const items=raw.memberships.map(membershipPlan);
        return cloudReply({schemaVersion:2,items,nextCursor:encodeCursor(raw.nextCursor,'membership')});
      }
      if(request.method==='GET'&&path.length===1&&path[0]==='channel-members'){
        if([...url.searchParams.keys()].sort().join(',')!=='channelId,companyId'||
          url.searchParams.getAll('companyId').length!==1||url.searchParams.getAll('channelId').length!==1)
          throw new MatrixAuthorityError(400);
        const companyId=url.searchParams.get('companyId')!,channelId=url.searchParams.get('channelId')!;
        if(!UUID.test(companyId)||!UUID.test(channelId))throw new MatrixAuthorityError(400);
        return cloudReply(membershipPlan(await rpc('company_project_reader_channel_members',{
          p_controller:controller,p_credential_digest:digest,p_company:companyId,p_channel:channelId})));
      }
      if(request.method==='POST'&&path.length===1&&path[0]==='membership'){
        if(url.search)throw new MatrixAuthorityError(400);const input=await cloudBody(request);
        exact(input,['schemaVersion','operation','companyId','channelId','roomId','companyGeneration','channelGeneration',
          'managerAssignmentEpoch','holderId','leaseToken','desiredReaderPrincipals','excludedReaderPrincipals','policyWitness']);
        if(input.schemaVersion!==2||input.operation!=='reconciled'||!UUID.test(String(input.companyId))||
          !UUID.test(String(input.channelId))||!ROOM.test(String(input.roomId))||!generation(input.companyGeneration)||
          !generation(input.channelGeneration)||!generation(input.managerAssignmentEpoch)||!UUID.test(String(input.holderId))||
          !LEASE.test(String(input.leaseToken))||!DIGEST.test(String(input.policyWitness))||
          !Array.isArray(input.desiredReaderPrincipals)||input.desiredReaderPrincipals.length>100||
          !Array.isArray(input.excludedReaderPrincipals)||input.excludedReaderPrincipals.length>100||
          [...input.desiredReaderPrincipals,...input.excludedReaderPrincipals].some(value=>!UUID.test(String(value))))
          throw new MatrixAuthorityError(400);
        const raw=await rpc('company_project_reader_membership_reconciled',{
          p_controller:controller,p_credential_digest:digest,p_input:input});
        if(!object(raw))throw new MatrixAuthorityError(503);
        exact(raw,['schemaVersion','reconciled','companyId','channelId','roomId']);
        if(raw.schemaVersion!==2||raw.reconciled!==true||raw.companyId!==input.companyId||
          raw.channelId!==input.channelId||raw.roomId!==input.roomId)throw new MatrixAuthorityError(503);
        return cloudReply(raw);
      }
      if(request.method!=='POST'||path.length!==2||!UUID.test(path[0]??'')||
        !['lease','session','custody','receipt','file-grant','brief'].includes(path[1]??'')||url.search)throw new MatrixAuthorityError(400);
      const executor=path[0]!,resource=path[1]!;
      if(resource==='brief'&&!configuration.briefEnabled())throw new CloudAuthorityError(503,'not_configured');
      const input=await cloudBody(request,resource==='brief'?65536:8192);
      const binding=await currentReader(config,mas,rpc,controller,digest,executor);
      if(resource==='brief'){
        const value=briefCommitInput(input,binding);
        const raw=await rpc('company_project_brief_commit',{p_controller:controller,
          p_credential_digest:digest,p_executor:executor,p_input:value});
        if(!object(raw))throw new MatrixAuthorityError(503);
        exact(raw,['schemaVersion','accepted','briefVersion','baseVersion','sourceGeneration','asOf']);
        if(raw.schemaVersion!==3||raw.accepted!==true||!generation(raw.briefVersion)||!generation(raw.baseVersion)||
          Number(raw.baseVersion)>Number(raw.briefVersion)||raw.sourceGeneration!==value.sourceGeneration||
          !timestamp(raw.asOf))throw new MatrixAuthorityError(503);
        return cloudReply(raw);
      }
      if(input.schemaVersion!==2||typeof input.operation!=='string')throw new MatrixAuthorityError(400);
      if(resource==='file-grant'){
        exact(input,['schemaVersion','operation','companyId','projectId','sourceId','authorityGeneration',
          'sourceGeneration','assignmentEpoch','holderId','leaseToken']);
        if(input.operation!=='observe_file'||input.companyId!==binding.companyId||input.projectId!==binding.projectId||
          !UUID.test(String(input.sourceId))||!generation(input.authorityGeneration)||!generation(input.sourceGeneration)||
          input.assignmentEpoch!==binding.assignment.assignmentEpoch||!UUID.test(String(input.holderId))||
          !LEASE.test(String(input.leaseToken)))throw new MatrixAuthorityError(400);
        const token=randomBytes(32).toString('base64url');
        const raw=await rpc('company_project_reader_file_grant',{p_controller:controller,p_credential_digest:digest,
          p_executor:executor,p_input:input,p_token_digest:credentialDigest(token)});
        if(!object(raw))throw new MatrixAuthorityError(503);
        exact(raw,['schemaVersion','state','sourceId','file','downloadGrant']);
        if(raw.schemaVersion!==2||raw.state!=='ready'||raw.sourceId!==input.sourceId||!object(raw.downloadGrant))
          throw new MatrixAuthorityError(503);
        exact(raw.downloadGrant,['expiresAtMs']);
        if(!generation(raw.downloadGrant.expiresAtMs,true)||Number(raw.downloadGrant.expiresAtMs)<=Date.now())
          throw new MatrixAuthorityError(503);
        const file=fileRef(raw.file,binding.companyId,String((raw.file as Record<string,unknown>).channel_id));
        return cloudReply({schemaVersion:2,state:'ready',sourceId:raw.sourceId,file,
          serverUrl:driveOrigin(configuration.driveServerUrl?.()),
          downloadGrant:{token,expiresAtMs:raw.downloadGrant.expiresAtMs}});
      }
      if(resource==='receipt'){
        const value=receiptInput(input,binding);
        const raw=await rpc('company_project_reader_receipt_commit',{p_controller:controller,
          p_credential_digest:digest,p_executor:executor,p_input:value});
        if(!object(raw))throw new MatrixAuthorityError(503);
        exact(raw,['schemaVersion','recorded','sourceId','lastIngestedAt']);
        if(raw.schemaVersion!==2||raw.recorded!==true||raw.sourceId!==value.sourceId||
          typeof raw.lastIngestedAt!=='string'||!Number.isFinite(Date.parse(raw.lastIngestedAt)))
          throw new MatrixAuthorityError(503);
        return cloudReply(raw);
      }
      if(resource==='lease'){
        const acquire=input.operation==='acquire';exact(input,acquire?['schemaVersion','operation','assignmentEpoch','holderId']:
          ['schemaVersion','operation','assignmentEpoch','holderId','leaseToken']);
        if(!['acquire','renew','release'].includes(input.operation)||!generation(input.assignmentEpoch)||
          !UUID.test(String(input.holderId))||!acquire&&!LEASE.test(String(input.leaseToken)))throw new MatrixAuthorityError(400);
        if(input.assignmentEpoch!==binding.assignment.assignmentEpoch)throw new MatrixAuthorityError(403);
        const raw=await rpc('company_project_reader_controller',{p_controller:controller,p_credential_digest:digest,
          p_executor:executor,p_input:{operation:`lease-${input.operation}`,assignmentEpoch:input.assignmentEpoch,
            holderId:input.holderId,...acquire?{}:{leaseToken:input.leaseToken}}});
        if(!object(raw)||raw.schemaVersion!==2||typeof raw.held!=='boolean'||raw.assignmentEpoch!==input.assignmentEpoch)
          throw new MatrixAuthorityError(503);
        exact(raw,raw.held?['schemaVersion','held','executorId','holderId','leaseToken','leaseGeneration','assignmentEpoch',
          'acquiredAt','expiresAt']:['schemaVersion','held','assignmentEpoch']);
        if(raw.held&&(!UUID.test(String(raw.executorId))||raw.executorId!==executor||raw.holderId!==input.holderId||
          !LEASE.test(String(raw.leaseToken))||!generation(raw.leaseGeneration)||!generation(raw.expiresAt,true)||
          Number(raw.expiresAt)<=Date.now()))throw new MatrixAuthorityError(503);
        return raw.held?cloudReply({schemaVersion:2,state:'held',executorId:raw.executorId,holderId:raw.holderId,
          leaseToken:raw.leaseToken,leaseGeneration:raw.leaseGeneration,assignmentEpoch:raw.assignmentEpoch,
          expiresAtMs:raw.expiresAt}):cloudReply({schemaVersion:2,state:'free',assignmentEpoch:raw.assignmentEpoch});
      }
      if(resource==='custody'){
        const put=input.operation==='put';exact(input,put?['schemaVersion','operation','assignmentEpoch','holderId','leaseToken',
          'storeGeneration','sealedCiphertext']:['schemaVersion','operation','assignmentEpoch','holderId','leaseToken','storeGeneration']);
        if(!['get','put'].includes(input.operation)||!generation(input.assignmentEpoch)||!generation(input.storeGeneration)||
          !UUID.test(String(input.holderId))||!LEASE.test(String(input.leaseToken))||
          put&&!SEALED.test(String(input.sealedCiphertext)))throw new MatrixAuthorityError(400);
        if(input.assignmentEpoch!==binding.assignment.assignmentEpoch||input.storeGeneration!==binding.assignment.storeGeneration)
          throw new MatrixAuthorityError(403);
        const raw=await rpc('company_project_reader_controller',{p_controller:controller,p_credential_digest:digest,
          p_executor:executor,p_input:{operation:`custody-${input.operation}`,assignmentEpoch:input.assignmentEpoch,
            holderId:input.holderId,leaseToken:input.leaseToken,storeGeneration:input.storeGeneration,
            ...(put?{expectedGeneration:binding.assignment.custodyGeneration,sealed:input.sealedCiphertext}:{})}});
        if(!object(raw))throw new MatrixAuthorityError(503);
        exact(raw,['schemaVersion','executorId','assignmentEpoch','storeGeneration','generation','sealed']);
        if(raw.schemaVersion!==2||raw.executorId!==executor||raw.assignmentEpoch!==input.assignmentEpoch||
          raw.storeGeneration!==input.storeGeneration||!generation(raw.generation,true)||
          Number(raw.generation)===0&&raw.sealed!==null||Number(raw.generation)>0&&
            (!SEALED.test(String(raw.sealed))||put&&raw.sealed!==input.sealedCiphertext))throw new MatrixAuthorityError(503);
        return Number(raw.generation)===0?cloudReply({schemaVersion:2,state:'empty',assignmentEpoch:raw.assignmentEpoch,
          storeGeneration:raw.storeGeneration,custodyGeneration:0}):cloudReply({schemaVersion:2,state:'published',
          assignmentEpoch:raw.assignmentEpoch,storeGeneration:raw.storeGeneration,custodyGeneration:raw.generation,
          sealedCiphertext:raw.sealed});
      }
      exact(input,['schemaVersion','operation','assignmentEpoch','holderId','leaseToken','storeGeneration']);
      if(!['create','rotate'].includes(input.operation)||!generation(input.assignmentEpoch)||!generation(input.storeGeneration)||
        !UUID.test(String(input.holderId))||!LEASE.test(String(input.leaseToken))||
        input.assignmentEpoch!==binding.assignment.assignmentEpoch||input.storeGeneration!==binding.assignment.storeGeneration)
        throw new MatrixAuthorityError(400);
      const held={holderId:input.holderId,leaseToken:input.leaseToken,assignmentEpoch:input.assignmentEpoch,
        storeGeneration:input.storeGeneration};
      const rotate=input.operation==='rotate';
      const retain=(operationId:string,sessionId:string,stale:boolean)=>rpc('company_project_reader_session_retain',{
        p_controller:controller,p_credential_digest:digest,p_executor:executor,
        p_input:{schemaVersion:1,operationId,sessionId,stale}});
      const sessionBegin=()=>rpc('company_project_reader_controller',{p_controller:controller,p_credential_digest:digest,
        p_executor:executor,p_input:{operation:'session-begin',action:input.operation,...held}});
      let begun=await sessionBegin();
      // A rotate whose request died before its outcome stays pending and blocks every
      // later begin. Take over only one older than any live request (SQL decides).
      if(rotate&&object(begun)&&begun.providerAllowed===false&&begun.action==='rotate'&&
        typeof begun.sessionOperationId==='string'&&UUID.test(begun.sessionOperationId)&&
        typeof begun._sessionId==='string'&&/^[A-Za-z0-9]{1,255}$/.test(begun._sessionId)&&
        isRetained(await retain(begun.sessionOperationId,begun._sessionId,true)))begun=await sessionBegin();
      if(!object(begun))throw new MatrixAuthorityError(503);
      exact(begun,['schemaVersion','sessionOperationId','action','providerAllowed','reader','companyId','projectId',
        '_issuer','_masUser','_sessionId']);
      const begunBinding=privateReader({schemaVersion:begun.schemaVersion,reader:begun.reader,companyId:begun.companyId,
        projectId:begun.projectId,_issuer:begun._issuer,_masUser:begun._masUser,_sessionId:begun._sessionId},config.issuer);
      if(typeof begun.sessionOperationId!=='string'||!UUID.test(begun.sessionOperationId)||begun.action!==input.operation||
        begun.providerAllowed!==true||begunBinding.assignment.executorId!==binding.assignment.executorId||
        begunBinding.assignment.assignmentEpoch!==binding.assignment.assignmentEpoch||
        begunBinding.assignment.storeGeneration!==binding.assignment.storeGeneration||begunBinding.sessionId!==binding.sessionId||
        rotate&&!binding.sessionId)
        throw new MatrixAuthorityError(503);
      const operationId=begun.sessionOperationId;
      const keep=(code:SessionOutcomeCode)=>keepSessionAfterRotation('company-project-reader',code,operationId,
        ()=>retain(operationId,binding.sessionId!,false));
      const abandon=async(session:string|null,expiresAt?:number)=>{
        await rpc('company_project_reader_controller',{p_controller:controller,p_credential_digest:digest,p_executor:executor,
          p_input:{operation:'session-abandon',operationId:begun.sessionOperationId,sessionId:session,
            expiresAt:expiresAt!==undefined&&Number.isFinite(expiresAt)?new Date(expiresAt).toISOString():null}}).catch(()=>{});
        if(!session)return;try{await mas.session('revoke',{sessionId:session});}catch{return;}
        await rpc('company_project_reader_controller',{p_controller:controller,p_credential_digest:digest,p_executor:executor,
          p_input:{operation:'session-revoked',sessionId:session}}).catch(()=>{});
      };
      const action=input.operation as 'create'|'rotate';let provider:unknown;
      try{provider=await mas.session(action,{issuer:binding.issuer,masUser:binding.masUser,executorId:executor,
        userId:binding.assignment.readerUserId,deviceId:binding.assignment.deviceId,
        operationId:begun.sessionOperationId,...binding.sessionId?{sessionId:binding.sessionId}:{}});}catch(error){
        await (rotate?keep(`provider_${unavailableReasonOf(error)}`):abandon(null));throw new MatrixAuthorityError(503);}
      const data=object(provider)&&object(provider.data)?provider.data:null;
      const attrs=data&&object(data.attributes)?data.attributes:null;const session=data?.id;
      const expiresAt=typeof attrs?.expires_at==='string'?Date.parse(attrs.expires_at):NaN;
      const known=typeof session==='string'&&/^[A-Za-z0-9]{1,255}$/.test(session)?session:null;
      let stage:SessionOutcomeCode='provider_response_invalid';let withdrawn=false;
      try{
        if(typeof session!=='string'||!/^[A-Za-z0-9]{1,255}$/.test(session)||
          action==='rotate'&&session!==binding.sessionId||typeof attrs?.access_token!=='string'||attrs.access_token.length<32||
          attrs.access_token.length>8192||/[\r\n\0]/.test(attrs.access_token)||!Number.isSafeInteger(expiresAt)||
          expiresAt<=Date.now()||expiresAt>Date.now()+3_605_000)throw new MatrixAuthorityError(503);
        stage='authority_changed';
        // A 403 from the fresh check is a known post-issuance withdrawal (MAS locked/deactivated
        // the identity, or SQL denied the assignment): revoke the exact session. A fence that
        // moved while the identity stays authorised, or a transport failure, keeps it.
        const after=await currentReader(config,mas,rpc,controller,digest,executor).catch((error:unknown)=>{
          withdrawn=error instanceof MatrixAuthorityError&&error.status===403;throw error;});
        if(after.assignment.assignmentEpoch!==binding.assignment.assignmentEpoch||
          after.assignment.storeGeneration!==binding.assignment.storeGeneration)throw new MatrixAuthorityError(403);
        stage='commit_refused';
        const committed=await rpc('company_project_reader_controller',{p_controller:controller,p_credential_digest:digest,
          p_executor:executor,p_input:{operation:'session-commit',operationId:begun.sessionOperationId,sessionId:session,
            expiresAt:new Date(expiresAt).toISOString(),...held}});
        if(!object(committed))throw new MatrixAuthorityError(503);
        exact(committed,['schemaVersion','committed','sessionState']);
        if(committed.schemaVersion!==2||committed.committed!==true||committed.sessionState!=='active')
          throw new MatrixAuthorityError(503);
      }catch(error){
        // A rotate never names a new session: keep it unless its authority was proven withdrawn.
        await (rotate&&!withdrawn?keep(stage):abandon(known,Number.isSafeInteger(expiresAt)?expiresAt:undefined));throw error;}
      return cloudReply({schemaVersion:2,state:'active',assignmentEpoch:binding.assignment.assignmentEpoch,
        storeGeneration:binding.assignment.storeGeneration,accessToken:attrs.access_token,expiresAtMs:expiresAt});
    }catch(error){return failure(error);}
  };
}


async function negotiatedV4(request:Request,path:readonly string[],url:URL,version:'4'|'4.1',
  controller:string,digest:string,config:Pick<MatrixAuthorityConfig,'issuer'>,mas:MasAuthority,rpc:Rpc,
  configuration:{briefEnabled():boolean;driveServerUrl?():string|undefined;homeserverUrl?():string|undefined;
    checkpointReader?:ProjectSourceCheckpointReader}
):Promise<Response|null>{
  const { createCompanyProjectReaderHandlersV41 } = await import('./company-project-reader-v4.ts');
  const handlers=createCompanyProjectReaderHandlersV41(controller,digest,rpc,configuration.driveServerUrl);
  if(request.method==='GET'&&path.length===1&&path[0]==='work'){
    if([...url.searchParams.keys()].some(key=>key!=='cursor')||url.searchParams.getAll('cursor').length>1)
      throw new MatrixAuthorityError(400);
    return cloudReply(await handlers.work(url.searchParams.get('cursor')));
  }
  if(request.method!=='POST'||path.length!==2||!UUID.test(path[0]??'')||url.search){
    if(request.method==='POST'&&path.length===2&&UUID.test(path[0]??'')&&!url.search
      &&['lease','session','custody'].includes(path[1]??''))return null;
    throw new MatrixAuthorityError(400);
  }
  const executor=path[0]!,resource=path[1]!;
  if(['lease','session','custody'].includes(resource))return null;
  if(!['receipt','brief','file-grant','project-snapshot','source-checkpoint'].includes(resource))
    throw new MatrixAuthorityError(400);
  if(resource==='brief'&&!configuration.briefEnabled())throw new CloudAuthorityError(503,'not_configured');
  if((resource==='project-snapshot'||resource==='source-checkpoint')&&version!=='4.1')
    throw new MatrixAuthorityError(400);
  if(resource==='receipt')return cloudReply(await handlers.receipt(executor,
    requestValue(CompanyProjectBrainReceiptV4Schema,await cloudBody(request,32768))));
  if(resource==='brief')return cloudReply(await handlers.summary(executor,
    requestValue(CompanyProjectBrainSummaryCommitV4Schema,await cloudBody(request,65536))));
  if(resource==='file-grant')return cloudReply(await handlers.fileGrant(executor,
    requestValue(CompanyProjectBrainFileGrantRequestV41Schema,await cloudBody(request,8192))));
  if(resource==='project-snapshot')return cloudReply(await handlers.projectSnapshot(executor,
    requestValue(CompanyProjectBrainSnapshotRequestV41Schema,await cloudBody(request,8192))));
  const input=requestValue(CompanyProjectBrainCheckpointRequestV41Schema,await cloudBody(request,8192));
  const fresh=await handlers.sourceCheckpoint(executor,input);
  if(fresh.state==='caught_up'&&Date.parse(fresh.checkpointValidUntil)>Date.now()+30_000)return cloudReply(fresh);
  const binding=await currentReader(config,mas,rpc,controller,digest,executor);
  const target=await handlers.checkpointTarget(executor,input);
  if(target.companyId!==binding.companyId||target.projectId!==binding.projectId)
    throw new MatrixAuthorityError(503);
  const homeserver=configuration.homeserverUrl?.();
  if(!homeserver)throw new CloudAuthorityError(503,'not_configured');
  const sessions=chatViewSessions({mas,rpc,homeserverUrl:homeserver});
  const http=sessions.http({principal:binding.assignment.readerPrincipal,issuer:binding.issuer,masUser:binding.masUser});
  let checkpoint;
  try{
    checkpoint=await (configuration.checkpointReader??readProjectSourceCheckpoint)({http,roomId:target.roomId,
      readerUserId:binding.assignment.readerUserId});
  }catch(error){
    throw new CloudAuthorityError(503,'source_checkpoint_unavailable');
  }
  return cloudReply(await handlers.checkpointRecord(executor,{...input,...checkpoint,
    provenance:'matrix_sync'}));
}
