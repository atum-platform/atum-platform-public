import { createHash, createHmac, randomUUID } from "node:crypto";
import {z} from "zod";

const UUID=/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/u;
const PREFIX=/^v1\/([0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12})\/([0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12})\/$/u;
class BackupInventoryError extends Error{
  constructor(detail:unknown){super(detail instanceof Error?detail.message:'home_erasure_backup_unavailable')}
}
export const HOME_ERASURE_SETTLE_MS=24*60*60*1000;

const id=z.string().regex(UUID),integer=z.number().int().positive().max(Number.MAX_SAFE_INTEGER);
const instant=z.iso.datetime({offset:true});
const nativeLocalItem=z.strictObject({kind:z.enum(['home','local_snapshot']),ref:z.string().regex(/^sha256:[a-f0-9]{64}$/u)});
const nativeDerivedItem=z.strictObject({kind:z.literal('derived'),ref:z.string().min(1).max(1024)});
const nativeBackupItem=z.strictObject({kind:z.literal('backup_object'),ref:z.string().regex(/^s3:\/\/[a-z0-9][a-z0-9.-]+\/[^\s]+$/u).max(2048),
  version:z.string().min(1).max(1024)});
const nativeItem=z.discriminatedUnion('kind',[nativeLocalItem,nativeDerivedItem,nativeBackupItem]);
const observation={state:z.enum(['deleted','absent','pending','failed']),observedAt:instant};
// Wire spelling follows the coordinator-owned contract; internal inventory/RPC
// spelling stays compatible with the existing platform adapters.
const witnessRuntime=z.strictObject({host_id:id,runtime_generation:integer,agent_id:id});
const witnessScope=z.discriminatedUnion('kind',[
  z.strictObject({kind:z.literal('company'),company_id:id,incarnation:integer}),
  z.strictObject({kind:z.literal('pair'),company_id:id,pair_id:id,incarnation:integer})]);
const witnessObservation={state:observation.state,observed_at:instant};
export const CompanyErasureWitnessSchema=z.strictObject({profile:z.literal('atum.company-erasure-witness/1'),
  operation_id:id,scope:witnessScope,runtime:witnessRuntime,
  items:z.array(z.discriminatedUnion('kind',[nativeLocalItem.extend(witnessObservation),nativeDerivedItem.extend(witnessObservation),nativeBackupItem.extend(witnessObservation)]))
    .max(10000),complete:z.boolean(),issued_at:instant}).transform(w=>({
      profile:w.profile,operationId:w.operation_id,
      scope:{kind:w.scope.kind,companyId:w.scope.company_id,incarnation:w.scope.incarnation,
        ...('pair_id' in w.scope?{pairId:w.scope.pair_id}:{})},
      runtime:{hostId:w.runtime.host_id,runtimeGeneration:w.runtime.runtime_generation,agentId:w.runtime.agent_id},
      items:w.items.map(({observed_at,...item})=>({...item,observedAt:observed_at})),
      complete:w.complete,issuedAt:w.issued_at}));
export interface NativeErasureRuntime {hostId:string;runtimeGeneration:number;agentId:string}
export interface NativeErasureItem {kind:'home'|'local_snapshot'|'backup_object'|'derived';ref:string;version?:string}
export interface NativeErasureScope {kind:'company'|'pair';companyId:string;pairId?:string;incarnation:number}
export interface NativeErasureInventory {
  revision:number;scope:NativeErasureScope;sealed:boolean;
  runtimes:Array<{runtime:NativeErasureRuntime;items:NativeErasureItem[]}>;
  objectStores:Array<{bucket:string;prefix:string}>;
}
export interface NativeErasureObservation {runtime:NativeErasureRuntime|null;item:NativeErasureItem}
export interface NativeErasureReport {inventoryRevision:number;verified:boolean;
  missingItems:NativeErasureObservation[];unexpectedItems:NativeErasureObservation[];
  witnessOperations:Array<{operationId:string;sha256:string}>}
export interface NativeErasureWitnessVerifier {
  witnesses(item:HomeErasureItem):Promise<unknown[]>;
  // D1 checks enrolled HOST authority bound to this retired runtime, not a live
  // process bearer that removal has already revoked. The worker cannot attest it.
  verify(witness:unknown,runtime:NativeErasureRuntime):Promise<boolean>;
}
const runtimeKey=(runtime:NativeErasureRuntime)=>JSON.stringify([runtime.hostId,runtime.agentId,runtime.runtimeGeneration]);
const itemKey=(item:NativeErasureItem)=>JSON.stringify([item.kind,item.ref,item.version??null]);
const sameScope=(a:NativeErasureScope,b:NativeErasureScope)=>a.kind===b.kind&&a.companyId===b.companyId&&
  a.pairId===b.pairId&&a.incarnation===b.incarnation;
export async function verifyNativeErasure(item:HomeErasureItem,verifier?:NativeErasureWitnessVerifier,
  now=Date.now()):Promise<NativeErasureReport>{
  const inventory=item.nativeInventory;
  const report:NativeErasureReport={inventoryRevision:inventory?.revision??0,verified:false,
    missingItems:[],unexpectedItems:[...(item.nativeUnexpectedItems??[])],witnessOperations:[]};
  if(!inventory||!verifier)return report;
  if(!Number.isSafeInteger(inventory.revision)||inventory.revision<1||inventory.scope.companyId!==item.ownerPrincipal||
    inventory.runtimes.length===0||inventory.runtimes.some(r=>r.runtime.agentId!==item.agentPrincipal||r.items.length===0))return report;
  report.unexpectedItems=report.unexpectedItems.filter(e=>!inventory.runtimes.some(r=>
    (e.runtime===null||runtimeKey(r.runtime)===runtimeKey(e.runtime))&&r.items.some(i=>itemKey(i)===itemKey(e.item))));
  const remaining=new Map<string,NativeErasureObservation>();
  for(const entry of inventory.runtimes)for(const target of entry.items){
    if(!nativeItem.safeParse(target).success)throw Error('home_erasure_native_inventory_invalid');
    remaining.set(runtimeKey(entry.runtime)+itemKey(target),{runtime:entry.runtime,item:target});
  }
  const cleanupAt=Date.parse(item.localCleanupAt??"");
  let invalid=!Number.isFinite(cleanupAt);
  const seenOperations=new Map<string,string>();
  for(const raw of await verifier.witnesses(item)){
    const parsed=CompanyErasureWitnessSchema.safeParse(raw);
    if(!parsed.success){invalid=true;continue}
    const w=parsed.data;
    const digest=createHash('sha256').update(canonicalJson(raw)).digest('hex');
    if(seenOperations.has(w.operationId)&&seenOperations.get(w.operationId)!==digest){invalid=true;continue}
    seenOperations.set(w.operationId,digest);
    const expectedRuntime=inventory.runtimes.find(r=>runtimeKey(r.runtime)===runtimeKey(w.runtime));
    if(!await verifier.verify(raw,expectedRuntime?.runtime??w.runtime)){invalid=true;continue}
    report.witnessOperations.push({operationId:w.operationId,sha256:digest});
    const knownRuntime=inventory.runtimes.some(r=>runtimeKey(r.runtime)===runtimeKey(w.runtime));
    if(!sameScope(w.scope,inventory.scope)||!knownRuntime||Date.parse(w.issuedAt)>now||Date.parse(w.issuedAt)<cleanupAt){invalid=true}
    const seen=new Set<string>();
    for(const {state,observedAt,...target} of w.items){
      const key=runtimeKey(w.runtime)+itemKey(target);
      if(seen.has(key)){invalid=true;continue}seen.add(key);
      if(!remaining.has(key)){
        // A duplicate successful witness is harmless; truly unknown items remain
        // durable evidence and block completion, even when marked absent.
        const expected=inventory.runtimes.some(r=>runtimeKey(r.runtime)===runtimeKey(w.runtime)&&r.items.some(i=>itemKey(i)===itemKey(target)));
        if(!expected)report.unexpectedItems.push({runtime:w.runtime,item:target});
      }
      if(sameScope(w.scope,inventory.scope)&&knownRuntime&&(state==='deleted'||state==='absent')&&
        Date.parse(observedAt)>=cleanupAt&&Date.parse(observedAt)<=Date.parse(w.issuedAt))remaining.delete(key);
      else if(state==='pending'||state==='failed'||Date.parse(observedAt)>Date.parse(w.issuedAt))invalid=true;
    }
  }
  report.missingItems=[...remaining.values()];
  report.verified=inventory.sealed&&!invalid&&report.missingItems.length===0&&report.unexpectedItems.length===0;
  return report;
}
export function canonicalJson(value:unknown):string{
  if(value===null||typeof value!=='object')return JSON.stringify(value);
  if(Array.isArray(value))return '['+value.map(canonicalJson).join(',')+']';
  return '{'+Object.keys(value).sort().map(k=>JSON.stringify(k)+':'+canonicalJson((value as Record<string,unknown>)[k])).join(',')+'}';
}

export interface HomeErasureItem {
  membershipIncarnation:string;erasureId:string;ownerPrincipal:string;agentPrincipal:string;
  executorId:string;homeId:string;placementRevision:number;homeEpoch:number;objectPrefix:string;
  state:'authorized'|'fenced_pending';localCleanup:'required'|'recorded';writeFence:'required'|'recorded';
  localCleanupAt:string|null;
  backupExpectedAt:string|null;backupHealth:'pending'|'verified'|'overdue'|'unhealthy'|null;
  pendingSnapshots:number|null;snapshotIds:string[]|null;storageEmptyAt:string|null;settleUntil:string|null;
  storageReverifiedAt:string|null;failureCount:number;
  nativeRequired?:boolean;nativeInventory?:NativeErasureInventory|null;
  nativeUnexpectedItems?:NativeErasureObservation[];
}
export interface HomeErasureAuthority {
  claim(workerId:string):Promise<HomeErasureItem[]>
  refresh?(item:HomeErasureItem):Promise<HomeErasureItem>
  progress(workerId:string,input:{operation:'fenced'|'storage_reverified'|'complete';erasureId:string}|
    {operation:'storage_empty';erasureId:string;deletedVersions:number}|
    {operation:'backup_capture';erasureId:string;snapshotIds:string[];policyEnabled:boolean;volumeTagged:boolean}|
    {operation:'backup_inventory';erasureId:string;remainingSnapshotIds:string[];lateSnapshotIds:string[];
      policyEnabled:boolean;volumeTagged:boolean}|
    {operation:'native_inventory';erasureId:string;report:NativeErasureReport}|
    {operation:'defer';erasureId:string;reason:'local_pending'|'settle_pending'|'storage_unavailable'|'backup_unavailable';
      retrySeconds:number}):Promise<void>
}
export interface HomeErasureStorage {
  erase(item:HomeErasureItem):Promise<number>
  empty(item:HomeErasureItem):Promise<boolean>
  captureBackups(item:HomeErasureItem):Promise<{snapshotIds:string[];policyEnabled:boolean;volumeTagged:boolean}>
  verifyBackups(item:HomeErasureItem,recordedSnapshotIds:string[]):Promise<{
    remainingSnapshotIds:string[];lateSnapshotIds:string[];policyEnabled:boolean;volumeTagged:boolean}>
  nativeObjects?(item:HomeErasureItem):Promise<NativeErasureItem[]>
}
export interface HomeErasureSweepResult {claimed:number;fenced:number;localPending:number;settlePending:number;
  settleRestarted:number;backupPending:number;backupOverdue:number;completed:number;failed:number}

export async function companyPrivateCosErasureWorker(input:{authority:HomeErasureAuthority;storage:HomeErasureStorage;
  nativeWitnessVerifier?:NativeErasureWitnessVerifier;workerId?:string;now?:()=>number}):Promise<HomeErasureSweepResult>{
  const workerId=input.workerId??randomUUID(),now=input.now??Date.now;
  const result:HomeErasureSweepResult={claimed:0,fenced:0,localPending:0,settlePending:0,settleRestarted:0,
    backupPending:0,backupOverdue:0,completed:0,failed:0};
  const items=await input.authority.claim(workerId);result.claimed=items.length;
  for(const original of items){
    let item=original;
    let nativeFindings:NativeErasureObservation[]=[];
    const nativeReport=async(target:HomeErasureItem)=>{
      const report=await verifyNativeErasure({...target,nativeUnexpectedItems:[...(target.nativeUnexpectedItems??[]),...nativeFindings]},input.nativeWitnessVerifier,now());
      if(!input.storage.nativeObjects)report.verified=false;
      else if(target.nativeInventory){
        const expected=new Set(target.nativeInventory.runtimes.flatMap(r=>r.items.map(itemKey)));
        for(const discovered of await input.storage.nativeObjects(target))if(!expected.has(itemKey(discovered)))
          report.unexpectedItems.push({runtime:null,item:discovered});
      }
      if(report.unexpectedItems.length>0)report.verified=false;
      nativeFindings=report.unexpectedItems;
      await input.authority.progress(workerId,{operation:'native_inventory',erasureId:item.erasureId,report});
      return report;
    };
    try{
      if(item.state==='authorized'){
        await input.authority.progress(workerId,{operation:'fenced',erasureId:item.erasureId});
        result.fenced+=1;item={...item,state:'fenced_pending'};
      }
      if(item.localCleanup==='required'||item.writeFence==='required'){
        await input.authority.progress(workerId,{operation:'defer',erasureId:item.erasureId,
          reason:'local_pending',retrySeconds:300});
        result.localPending+=1;continue
      }
      const nativeRequired=item.nativeRequired===true||item.nativeInventory!=null;
      if(nativeRequired){
        await nativeReport(item);
        if(!item.nativeInventory){
          await input.authority.progress(workerId,{operation:'defer',erasureId:item.erasureId,reason:'local_pending',retrySeconds:300});
          result.localPending+=1;continue
        }
        // Host witness completeness gates completion, not the independently
        // authorized S3 delete. Requiring a host's S3-deleted ACK before the
        // eraser deletes those objects would deadlock (hosts have no delete IAM).
      }
      if(item.snapshotIds===null){
        let capture:{snapshotIds:string[];policyEnabled:boolean;volumeTagged:boolean};
        try{capture=await input.storage.captureBackups(item)}catch(error){throw new BackupInventoryError(error)}
        await input.authority.progress(workerId,{operation:'backup_capture',erasureId:item.erasureId,...capture});
        item={...item,snapshotIds:capture.snapshotIds};
        if(!capture.policyEnabled||!capture.volumeTagged){result.backupPending+=1;result.backupOverdue+=1;continue}
      }
      if(item.storageEmptyAt===null){
        const deletedVersions=await input.storage.erase(item);
        await input.authority.progress(workerId,{operation:'storage_empty',erasureId:item.erasureId,deletedVersions});
        result.settlePending+=1;continue
      }
      if(item.settleUntil===null||Date.parse(item.settleUntil)>now()){
        await input.authority.progress(workerId,{operation:'defer',erasureId:item.erasureId,
          reason:'settle_pending',retrySeconds:Math.max(60,Math.min(86400,Math.ceil(
            ((item.settleUntil?Date.parse(item.settleUntil):now()+HOME_ERASURE_SETTLE_MS)-now())/1000)))});
        result.settlePending+=1;continue
      }
      if(!await input.storage.empty(item)){
        const deletedVersions=await input.storage.erase(item);
        await input.authority.progress(workerId,{operation:'storage_empty',erasureId:item.erasureId,deletedVersions});
        result.settleRestarted+=1;continue
      }
      await input.authority.progress(workerId,{operation:'storage_reverified',erasureId:item.erasureId});
      let inventory:{remainingSnapshotIds:string[];lateSnapshotIds:string[];policyEnabled:boolean;volumeTagged:boolean};
      try{inventory=await input.storage.verifyBackups(item,item.snapshotIds??[])}catch(error){throw new BackupInventoryError(error)}
      await input.authority.progress(workerId,{operation:'backup_inventory',erasureId:item.erasureId,...inventory});
      if(!inventory.policyEnabled||!inventory.volumeTagged||inventory.remainingSnapshotIds.length>0||
        inventory.lateSnapshotIds.length>0){
        result.backupPending+=1;
        if(!inventory.policyEnabled||!inventory.volumeTagged||
          item.backupExpectedAt!==null&&Date.parse(item.backupExpectedAt)<=now())result.backupOverdue+=1;
        continue
      }
      if(!await input.storage.empty(item)){
        const deletedVersions=await input.storage.erase(item);
        await input.authority.progress(workerId,{operation:'storage_empty',erasureId:item.erasureId,deletedVersions});
        result.settleRestarted+=1;continue
      }
      if(nativeRequired){
        // Final CAS is enforced again in SQL. Never finish using an earlier
        // claim/in-memory ACK after a restore, new generation or incarnation.
        if(!input.authority.refresh){result.localPending+=1;continue}
        const fresh=await input.authority.refresh(item);
        if(fresh.nativeInventory?.revision!==item.nativeInventory?.revision){result.localPending+=1;continue}
        const report=await nativeReport(fresh);
        if(!report.verified){
          await input.authority.progress(workerId,{operation:'defer',erasureId:item.erasureId,reason:'local_pending',retrySeconds:300});
          result.localPending+=1;continue
        }
      }
      await input.authority.progress(workerId,{operation:'complete',erasureId:item.erasureId});
      result.completed+=1;
    }catch(error){
      result.failed+=1;
      const failureReason=error instanceof BackupInventoryError?'backup_unavailable' as const:'storage_unavailable' as const;
      await input.authority.progress(workerId,{operation:'defer',erasureId:item.erasureId,
        reason:failureReason,retrySeconds:failureReason==='backup_unavailable'?3600:
          Math.min(86400,300*2**Math.min(item.failureCount,8))}).catch(()=>{});
    }
  }
  return result;
}
export interface AwsCredentials {accessKeyId:string;secretAccessKey:string;sessionToken?:string}
const sha256=(value:string|Buffer)=>createHash('sha256').update(value).digest('hex');
const hmac=(key:Buffer|string,value:string)=>createHmac('sha256',key).update(value).digest();
const encode=(value:string)=>encodeURIComponent(value).replace(/[!'()*]/gu,c=>`%${c.charCodeAt(0).toString(16).toUpperCase()}`);
function canonicalQuery(entries:Array<[string,string]>):string{
  return entries.map(([key,value])=>[encode(key),encode(value)] as const)
    .sort(([ak,av],[bk,bv])=>ak.localeCompare(bk)||av.localeCompare(bv)).map(([key,value])=>`${key}=${value}`).join('&');
}
export function signedHeaders(input:{method:string;url:URL;body?:string;region:string;service:'s3'|'sts'|'ec2'|'dlm'|'ses'|'service';
  credentials:AwsCredentials;headers?:Record<string,string>;now?:Date}):Headers{
  const now=input.now??new Date(),amzDate=now.toISOString().replace(/[:-]|\.\d{3}/gu,''),date=amzDate.slice(0,8);
  const body=input.body??'',headers:Record<string,string>={host:input.url.host,'x-amz-content-sha256':sha256(body),
    'x-amz-date':amzDate,...Object.fromEntries(Object.entries(input.headers??{}).map(([k,v])=>[k.toLowerCase(),v]))};
  if(input.credentials.sessionToken)headers['x-amz-security-token']=input.credentials.sessionToken;
  const names=Object.keys(headers).sort(),canonicalHeaders=names.map(name=>`${name}:${headers[name]!.trim().replace(/\s+/gu,' ')}\n`).join('');
  const query=canonicalQuery([...input.url.searchParams.entries()]);
  const request=[input.method,input.url.pathname||'/',query,canonicalHeaders,names.join(';'),sha256(body)].join('\n');
  const scope=`${date}/${input.region}/${input.service}/aws4_request`;
  const stringToSign=['AWS4-HMAC-SHA256',amzDate,scope,sha256(request)].join('\n');
  const signing=hmac(hmac(hmac(hmac(`AWS4${input.credentials.secretAccessKey}`,date),input.region),input.service),'aws4_request');
  headers.authorization=`AWS4-HMAC-SHA256 Credential=${input.credentials.accessKeyId}/${scope},SignedHeaders=${names.join(';')},Signature=${createHmac('sha256',signing).update(stringToSign).digest('hex')}`;
  const answer=new Headers();for(const [key,value] of Object.entries(headers))if(key!=='host')answer.set(key,value);return answer;
}
const xmlEscape=(value:string)=>value.replaceAll('&','&amp;').replaceAll('<','&lt;').replaceAll('>','&gt;')
  .replaceAll('"','&quot;').replaceAll("'",'&apos;');
const xmlUnescape=(value:string)=>value.replace(/&#(x[0-9a-f]+|\d+);|&(amp|lt|gt|quot|apos);/giu,(_all,named,namedEntity)=>{
  if(named)return String.fromCodePoint(String(named).toLowerCase().startsWith('x')?Number.parseInt(String(named).slice(1),16):Number(named));
  return ({amp:'&',lt:'<',gt:'>',quot:'"',apos:"'"} as Record<string,string>)[String(namedEntity)]??'';
});
const tag=(xml:string,name:string)=>new RegExp(`<${name}>([\\s\\S]*?)<\\/${name}>`,'u').exec(xml)?.[1];
const redactAwsError=(value:string)=>value
  .replace(/<(AccessKeyId|SecretAccessKey|SessionToken)>[\s\S]*?<\/\1>/giu,'<$1>[REDACTED]</$1>')
  .replace(/("(?:AccessKeyId|SecretAccessKey|SessionToken)"\s*:\s*")[^"]*"/giu,'$1[REDACTED]"')
  .replace(/\b(?:AKIA|ASIA)[A-Z0-9]{12,}\b/gu,'[REDACTED_ACCESS_KEY]')
  .replace(/(?:AWS_ACCESS_KEY_ID|AWS_SECRET_ACCESS_KEY|AWS_SESSION_TOKEN)=[^\s]+/giu,'[REDACTED_CREDENTIAL]');
function backupUnavailable(service:string,status:number|string,body:string):Error{
  let json:Record<string,unknown>|null=null;try{json=JSON.parse(body) as Record<string,unknown>}catch{}
  const rawCode=tag(body,'Code')??json?.Code??json?.code??json?.__type;
  const rawMessage=tag(body,'Message')??json?.Message??json?.message;
  const code=redactAwsError(String(rawCode??'Unknown')).split('#').at(-1)!.slice(0,128);
  const message=redactAwsError(String(rawMessage??'AWS request failed')).replace(/\s+/gu,' ').trim().slice(0,512);
  return Error(`home_erasure_backup_unavailable service=${service} status=${status} code=${code} message=${message}`);
}

export class AwsHomeErasureStorage implements HomeErasureStorage{
  private readonly options:{region:string;bucket:string;roleArn:string;stateVolumeId:string;
    backupBucket?:string;snapshotPolicyId:string;snapshotTag:string;issuer:AwsCredentials;fetchImpl:typeof fetch};
  constructor(options:{region:string;bucket:string;roleArn:string;stateVolumeId:string;
    backupBucket?:string;snapshotPolicyId:string;snapshotTag:string;issuer:AwsCredentials;fetchImpl:typeof fetch}){
    this.options=options;
  }
  private scopes(item:HomeErasureItem):Array<{bucket:string;prefix:string}>{
    const match=PREFIX.exec(item.objectPrefix);
    if(!match||match[1]!==item.ownerPrincipal||match[2]!==item.agentPrincipal)throw Error('home_erasure_scope_invalid');
    const stores=[{bucket:this.options.bucket,prefix:item.objectPrefix}];
    if(item.nativeRequired||item.nativeInventory){
      if(!item.nativeInventory||!this.options.backupBucket||item.nativeInventory.objectStores.length===0)
        throw Error('home_erasure_scope_invalid');
      for(const store of item.nativeInventory.objectStores){
        // S2 publishes both restore and work tiers below exactly this agent,
        // including parts uploaded before a missing manifest commit marker.
        if(store.bucket!==this.options.backupBucket||store.prefix!==`${item.ownerPrincipal}/${item.agentPrincipal}/`)
          throw Error('home_erasure_scope_invalid');
        if(!stores.some(s=>s.bucket===store.bucket&&s.prefix===store.prefix))stores.push(store);
      }
    }
    return stores;
  }
  private url(query:Array<[string,string]>,bucket=this.options.bucket):URL{
    const url=new URL(`https://${bucket}.s3.${this.options.region}.amazonaws.com/`);
    for(const [key,value] of query)url.searchParams.append(key,value);return url;
  }
  private async request(method:string,url:URL,credentials:AwsCredentials,body='',headers:Record<string,string>={}):Promise<Response>{
    const signed=signedHeaders({method,url,body,region:this.options.region,service:'s3',credentials,headers});
    const response=await this.options.fetchImpl(url,{method,headers:signed,...(body?{body}:{})});
    if(!response.ok)throw Error('home_erasure_s3_unavailable');return response;
  }
  private async assume(item:HomeErasureItem,store:{bucket:string;prefix:string}):Promise<AwsCredentials>{
    const resource=`arn:aws:s3:::${store.bucket}/${store.prefix}*`,bucket=`arn:aws:s3:::${store.bucket}`;
    const policy=JSON.stringify({Version:'2012-10-17',Statement:[
      {Effect:'Allow',Action:['s3:DeleteObject','s3:DeleteObjectVersion'],Resource:resource},
      {Effect:'Allow',Action:['s3:ListBucket','s3:ListBucketVersions'],Resource:bucket,
         Condition:{StringEquals:{'s3:prefix':store.prefix}}}]});
    const body=canonicalQuery([['Action','AssumeRole'],['Version','2011-06-15'],['RoleArn',this.options.roleArn],
      ['RoleSessionName',`erasure-${item.erasureId.replaceAll('-','')}`],['DurationSeconds','900'],
      ['SourceIdentity',`erasure-${item.erasureId}`],['Policy',policy],['Tags.member.1.Key','owner'],['Tags.member.1.Value',item.ownerPrincipal],
      ['Tags.member.2.Key','agent'],['Tags.member.2.Value',item.agentPrincipal],
      ['Tags.member.3.Key','erasure'],['Tags.member.3.Value',item.erasureId]]);
    const url=new URL(`https://sts.${this.options.region}.amazonaws.com/`),headers={'content-type':'application/x-www-form-urlencoded'};
    const signed=signedHeaders({method:'POST',url,body,region:this.options.region,service:'sts',credentials:this.options.issuer,headers});
    const response=await this.options.fetchImpl(url,{method:'POST',headers:signed,body});
    if(!response.ok)throw Error('home_erasure_sts_unavailable');const xml=await response.text();
    const accessKeyId=tag(xml,'AccessKeyId'),secretAccessKey=tag(xml,'SecretAccessKey'),sessionToken=tag(xml,'SessionToken');
    if(!accessKeyId||!secretAccessKey||!sessionToken)throw Error('home_erasure_sts_invalid');
    return {accessKeyId:xmlUnescape(accessKeyId),secretAccessKey:xmlUnescape(secretAccessKey),sessionToken:xmlUnescape(sessionToken)};
  }
  private async list(prefix:string,credentials:AwsCredentials,bucket:string):Promise<Array<{key:string;versionId:string}>>{
    const found:Array<{key:string;versionId:string}>=[];let keyMarker='',versionMarker='';
    const pages=new Set<string>();
    do{
      const query:Array<[string,string]>=[['encoding-type','url'],['prefix',prefix],['versions','']];
      if(keyMarker)query.push(['key-marker',keyMarker]);if(versionMarker)query.push(['version-id-marker',versionMarker]);
      const xml=await this.request('GET',this.url(query,bucket),credentials).then(response=>response.text());
      if(!/<ListVersionsResult(?:\s|>)/u.test(xml)||!['true','false'].includes(tag(xml,'IsTruncated')??''))
        throw Error('home_erasure_list_invalid');
      let parsed=0;
      for(const match of xml.matchAll(/<(Version|DeleteMarker)>([\s\S]*?)<\/\1>/gu)){
        parsed++;
        const key=tag(match[2]!,'Key'),versionId=tag(match[2]!,'VersionId');
        if(!key||!versionId)throw Error('home_erasure_list_invalid');
        const decoded=decodeURIComponent(xmlUnescape(key));
        if(!decoded.startsWith(prefix)||decoded===prefix)throw Error('home_erasure_scope_invalid');
        found.push({key:decoded,versionId:xmlUnescape(versionId)});
      }
      if(parsed!==[...xml.matchAll(/<(?:Version|DeleteMarker)(?:\s|\/|>)/gu)].length)throw Error('home_erasure_list_invalid');
      const truncated=tag(xml,'IsTruncated')==='true';keyMarker=truncated?decodeURIComponent(xmlUnescape(tag(xml,'NextKeyMarker')??'')):'';
      versionMarker=truncated?xmlUnescape(tag(xml,'NextVersionIdMarker')??''):'';
      if(truncated&&!keyMarker)throw Error('home_erasure_list_invalid');
      const page=JSON.stringify([keyMarker,versionMarker]);
      if(truncated&&pages.has(page))throw Error('home_erasure_list_invalid');pages.add(page);
    }while(keyMarker);return found;
  }
  private async emptyWith(store:{bucket:string;prefix:string},credentials:AwsCredentials):Promise<boolean>{
    const versions=await this.list(store.prefix,credentials,store.bucket);
    const current=await this.request('GET',this.url([['list-type','2'],['max-keys','1'],['prefix',store.prefix]],store.bucket),credentials)
      .then(response=>response.text());
    if(!/<ListBucketResult(?:\s|>)/u.test(current)||!['true','false'].includes(tag(current,'IsTruncated')??''))
      throw Error('home_erasure_list_invalid');
    return versions.length===0&&!/<Contents(?:\s|\/|>)/u.test(current)&&tag(current,'IsTruncated')==='false';
  }
  async empty(item:HomeErasureItem):Promise<boolean>{
    let empty=true;
    for(const store of this.scopes(item))if(!await this.emptyWith(store,await this.assume(item,store)))empty=false;
    return empty;
  }
  async erase(item:HomeErasureItem):Promise<number>{
    let deleted=0;
    for(const store of this.scopes(item)){
    const credentials=await this.assume(item,store),objects=await this.list(store.prefix,credentials,store.bucket);
    for(let offset=0;offset<objects.length;offset+=1_000){
      const batch=objects.slice(offset,offset+1_000),body=`<Delete xmlns="http://s3.amazonaws.com/doc/2006-03-01/">${batch.map(
        value=>`<Object><Key>${xmlEscape(value.key)}</Key><VersionId>${xmlEscape(value.versionId)}</VersionId></Object>`).join('')}<Quiet>true</Quiet></Delete>`;
      const xml=await this.request('POST',this.url([['delete','']],store.bucket),credentials,body,{
        'content-md5':createHash('md5').update(body).digest('base64'),'content-type':'application/xml'}).then(response=>response.text());
      if(!/<DeleteResult(?:\s|\/|>)/u.test(xml)||/<Error(?:\s|>)/u.test(xml))throw Error('home_erasure_delete_incomplete');deleted+=batch.length;
    }
    if(!await this.emptyWith(store,credentials))throw Error('home_erasure_delete_incomplete');
    }
    return deleted;
  }
  async nativeObjects(item:HomeErasureItem):Promise<NativeErasureItem[]>{
    const found:NativeErasureItem[]=[];
    for(const store of this.scopes(item).filter(s=>s.bucket!==this.options.bucket||s.prefix!==item.objectPrefix)){
      const objects=await this.list(store.prefix,await this.assume(item,store),store.bucket);
      found.push(...objects.map(object=>({kind:'backup_object' as const,ref:`s3://${store.bucket}/${object.key}`,version:object.versionId})));
    }
    return found;
  }
  private async ec2(entries:Array<[string,string]>):Promise<{response:Response;text:string}>{
    const body=canonicalQuery([['Action','DescribeSnapshots'],['Version','2016-11-15'],...entries]);
    const url=new URL(`https://ec2.${this.options.region}.amazonaws.com/`);
    const headers={'content-type':'application/x-www-form-urlencoded'};
    const signed=signedHeaders({method:'POST',url,body,region:this.options.region,service:'ec2',
      credentials:this.options.issuer,headers});
    const response=await this.options.fetchImpl(url,{method:'POST',headers:signed,body});
    return {response,text:await response.text()};
  }
  private snapshots(xml:string):Array<{id:string;startTime:string;state:string}>{
    if(!/<DescribeSnapshotsResponse(?:\s|>)/u.test(xml)||!/<snapshotSet(?:\s|\/|>)/u.test(xml))
      throw backupUnavailable('ec2:DescribeSnapshots','invalid','{"Code":"InvalidInventory","Message":"snapshot inventory is incomplete"}');
    const snapshots=[...xml.matchAll(/<item>\s*<snapshotId>([^<]+)<\/snapshotId>([\s\S]*?)<\/item>/gu)].flatMap(match=>{
      const id=match[1],body=match[0],startTime=tag(body,'startTime'),state=tag(body,'status')??tag(body,'state');
      return id&&startTime&&Number.isFinite(Date.parse(xmlUnescape(startTime)))&&state?
        [{id:xmlUnescape(id),startTime:xmlUnescape(startTime),state:xmlUnescape(state)}]:[];
    });
    if(snapshots.length!==[...xml.matchAll(/<snapshotId(?:\s|\/|>)/gu)].length)
      throw backupUnavailable('ec2:DescribeSnapshots','invalid','{"Code":"InvalidInventory","Message":"snapshot fields are incomplete"}');
    return snapshots;
  }
  private async allSnapshots():Promise<Array<{id:string;startTime:string;state:string}>>{
    const found:Array<{id:string;startTime:string;state:string}>=[];let nextToken='';const pages=new Set<string>();
    do{
      const entries:Array<[string,string]>=[['Owner.1','self'],['Filter.1.Name','volume-id'],
        ['Filter.1.Value.1',this.options.stateVolumeId],['Filter.2.Name','tag:aws:dlm:lifecycle-policy-id'],
        ['Filter.2.Value.1',this.options.snapshotPolicyId]];
      if(nextToken)entries.push(['NextToken',nextToken]);const {response,text}=await this.ec2(entries);
      if(!response.ok)throw backupUnavailable('ec2:DescribeSnapshots',response.status,text);
      found.push(...this.snapshots(text));nextToken=xmlUnescape(tag(text,'nextToken')??'');
      if(nextToken&&pages.has(nextToken))throw backupUnavailable('ec2:DescribeSnapshots','invalid','{"Code":"InvalidPagination"}');
      pages.add(nextToken);
    }while(nextToken);return found;
  }
  private async snapshotExists(id:string):Promise<boolean>{
    const {response,text}=await this.ec2([['SnapshotId.1',id],['Owner.1','self']]);
    if(!response.ok){if(/InvalidSnapshot\.NotFound/u.test(text))return false;
      throw backupUnavailable('ec2:DescribeSnapshots',response.status,text)}
    return this.snapshots(text).some(snapshot=>snapshot.id===id);
  }
  private async health():Promise<{policyEnabled:boolean;volumeTagged:boolean}>{
    const body=canonicalQuery([['Action','DescribeVolumes'],['Version','2016-11-15'],['VolumeId.1',this.options.stateVolumeId]]);
    const url=new URL(`https://ec2.${this.options.region}.amazonaws.com/`),headers={'content-type':'application/x-www-form-urlencoded'};
    const signed=signedHeaders({method:'POST',url,body,region:this.options.region,service:'ec2',
      credentials:this.options.issuer,headers});
    const volumeResponse=await this.options.fetchImpl(url,{method:'POST',headers:signed,body});
    const volumes=await volumeResponse.text();
    if(!volumeResponse.ok)throw backupUnavailable('ec2:DescribeVolumes',volumeResponse.status,volumes);
    const tags=[...volumes.matchAll(/<item>\s*<key>([\s\S]*?)<\/key>\s*<value>([\s\S]*?)<\/value>\s*<\/item>/gu)]
      .map(match=>[xmlUnescape(match[1]!),xmlUnescape(match[2]!)] as const);
    const volumeTagged=tags.some(([key,value])=>key==='backup'&&value===this.options.snapshotTag);
    const dlmUrl=new URL(`https://dlm.${this.options.region}.amazonaws.com/policies/${this.options.snapshotPolicyId}`);
    const dlmSigned=signedHeaders({method:'GET',url:dlmUrl,region:this.options.region,service:'dlm',
      credentials:this.options.issuer,headers:{accept:'application/json'}});
    const dlmResponse=await this.options.fetchImpl(dlmUrl,{method:'GET',headers:dlmSigned});
    const dlmText=await dlmResponse.text();
    if(!dlmResponse.ok)throw backupUnavailable('dlm:GetLifecyclePolicy',dlmResponse.status,dlmText);
    const value=JSON.parse(dlmText) as {Policy?:{State?:string}};
    return {policyEnabled:value.Policy?.State==='ENABLED',volumeTagged};
  }
  async captureBackups(item:HomeErasureItem):Promise<{snapshotIds:string[];policyEnabled:boolean;volumeTagged:boolean}>{
    if(!item.localCleanupAt)throw backupUnavailable('local','none','{"Code":"MissingCleanupTime","Message":"local cleanup time is required"}');
    const [snapshots,health]=await Promise.all([this.allSnapshots(),this.health()]);
    return {snapshotIds:[...new Set(snapshots.map(snapshot=>snapshot.id))].sort(),...health};
  }
  async verifyBackups(item:HomeErasureItem,recordedSnapshotIds:string[]):Promise<{
    remainingSnapshotIds:string[];lateSnapshotIds:string[];policyEnabled:boolean;volumeTagged:boolean}>{
    if(!item.localCleanupAt)throw backupUnavailable('local','none','{"Code":"MissingCleanupTime","Message":"local cleanup time is required"}');
    const [remaining,visible,health]=await Promise.all([
      Promise.all(recordedSnapshotIds.map(async id=>await this.snapshotExists(id)?id:null)),
      this.allSnapshots(),this.health()]);
    const recorded=new Set(recordedSnapshotIds),cleanup=Date.parse(item.localCleanupAt);
    const lateSnapshotIds=visible.filter(snapshot=>Date.parse(snapshot.startTime)<=cleanup&&!recorded.has(snapshot.id))
      .map(snapshot=>snapshot.id).sort();
    return {remainingSnapshotIds:remaining.filter((id):id is string=>id!==null).sort(),lateSnapshotIds,...health};
  }
}
