// Deterministic S0.N contract author. No runtime, database or deployment changes.
import { createHash } from 'node:crypto';
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { resolve, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
const root = resolve(dirname(fileURLToPath(import.meta.url)), '../..');
const check = process.argv.includes('--check');
const json = x => JSON.stringify(x, null, 2) + '\n';
const write = (path, body) => { path = resolve(root, path); if (check) { if (readFileSync(path,'utf8') !== body) throw Error(`drift: ${path}`); } else { mkdirSync(dirname(path), {recursive:true}); writeFileSync(path, body); } };
export const c = value => ({const:value});
export const e = (...values) => ({enum:values});
export const r = ref => ({ref});
export const o = (required, optional={}) => ({type:'object', required, optional, additional:false});
export const a = (items, max=100, min=0) => ({type:'array', items, min, max});
export const s = (max=512,min=1) => ({type:'string',min,max});
export const u = (...anyOf) => ({anyOf});
export const n = {type:'null'};
export const b = {type:'boolean'};
export const types = {
  uuid:{type:'string',min:36,max:36,pattern:'[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}'},
  digest:{type:'string',min:64,max:64,pattern:'[0-9a-f]{64}'},
  counter:{type:'integer',min:0,max:9007199254740991},
  generation:{type:'integer',min:1,max:9007199254740991},
  room_id:{type:'string',min:4,max:512,pattern:'![!-9;-~]{1,255}:[!-~]{1,255}'},
  event_id:{type:'string',min:2,max:512,pattern:'[$][!-~]+'},
  lease_token:{type:'string',min:32,max:512,pattern:'[A-Za-z0-9_-]{32,512}'},
  pair:o({companyId:r('uuid'),memberPrincipal:r('uuid'),membershipIncarnation:r('uuid')}),
  audience:u(
    o({kind:c('channel'),companyId:r('uuid'),channelId:r('uuid'),roomId:r('room_id'),audiencePartitionId:r('uuid'),disclosureEpoch:r('generation')}),
    o({kind:c('private_pair'),companyId:r('uuid'),memberPrincipal:r('uuid'),membershipIncarnation:r('uuid'),roomId:r('room_id'),audiencePartitionId:r('uuid'),disclosureEpoch:r('generation')})
  ),
  owner:o({kind:c('company'),companyId:r('uuid')}),
  payer:o({kind:c('company_wallet'),companyId:r('uuid')}),
  home:o({companyId:r('uuid'),agentPrincipal:r('uuid'),audiencePartitionId:r('uuid'),homeId:r('uuid'),disclosureEpoch:r('generation'),generation:r('counter')}),
  home_lease:o({homeId:r('uuid'),holderId:r('uuid'),leaseToken:r('lease_token'),leaseGeneration:r('generation'),expiresAtMs:r('generation')}),
  session_link:o({homeId:r('uuid'),threadRootEventId:r('event_id'),nativeSessionId:r('uuid'),conversationEpoch:r('generation'),profileDigest:r('digest')}),
  capability:o({profile:c('atum.company-agent/1'),runtime:c('cloud_agent'),toolProfile:c('peer'),promptSchemaSnapshot:c('conversation_epoch'),deltaStreaming:c(false)}),
  binding:o({schemaVersion:c(1),profile:c('atum.company-agent/1'),owner:r('owner'),agentPrincipal:r('uuid'),executorId:r('uuid'),assignmentEpoch:r('generation'),authorityGeneration:r('generation'),audience:r('audience'),home:r('home'),capability:r('capability')}),
  home_commit:o({schemaVersion:c(1),operation:c('commit'),operationId:r('uuid'),taskId:r('uuid'),home:r('home'),lease:r('home_lease'),expectedGeneration:r('counter'),generation:r('generation'),manifestKey:s(),manifestSha256:r('digest'),session:r('session_link')}),
  home_commit_result:o({schemaVersion:c(1),code:c('ok'),operationId:r('uuid'),homeId:r('uuid'),generation:r('generation'),committedAtMs:r('generation')}),
  home_transition:u(
    o({reason:e('join','leave','rejoin','authority_refresh'),before:r('home'),after:r('home'),migration:c('preserve_authorized_memory')}),
    o({reason:c('disclosure_change'),before:r('home'),after:r('home'),migration:c('fenced_authorized_content_only')}),
    o({reason:c('incarnation_retired'),before:r('home'),after:n,migration:c('no_restore')})
  ),
  slice:o({fundingReservationId:r('uuid'),cloudAdmissionReservationId:r('uuid'),payer:r('payer'),ceilingMicroProtons:r('generation'),computeSeconds:{type:'integer',min:1,max:86400},startedAtMs:r('counter'),hardDeadlineMs:r('generation'),expiresAtMs:r('generation'),settlementMarginMs:r('generation'),maxRequests:c(1000),maxConcurrent:c(8)}),
  grant:o({schemaVersion:c(2),state:c('active'),grantProfile:e('atum.company-ai/2','atum.company-private-cos/2'),owner:r('owner'),payer:r('payer'),agentPrincipal:r('uuid'),executorId:r('uuid'),taskId:r('uuid'),invocationId:r('uuid'),audience:r('audience'),lease:r('home_lease'),reservationId:r('uuid'),funding:c('company_wallet'),slice:r('slice'),alias:c('default'),model:c('nguyet-thuc'),effort:e('low','medium','high'),policyDigest:r('digest'),contextBudget:r('generation'),outputBudget:r('generation'),maxTurnMicroProtons:r('generation'),toolProfile:c('peer')}),
  dispatch:o({schemaVersion:c(2),state:c('dispatched'),modelToken:{type:'string',min:43,max:43,pattern:'[A-Za-z0-9_-]{43}'},binding:r('binding'),taskId:r('uuid'),invocationId:r('uuid'),grant:r('grant'),session:r('session_link')}),
  effects:o({effect:e('none','read_only','side_effect_possible','unknown'),tools:a({type:'string',min:1,max:64,pattern:'[A-Za-z0-9_.:/-]{1,64}'},12),blind:b}),
  recovery:u(
    o({effect:e('none','read_only'),decision:c('requeue'),attempt:{type:'integer',min:1,max:100},kind:e('chat','occurrence'),ageMs:r('counter'),stop:c(false),timedOut:c(false),exhausted:c(false)}),
    o({effect:c('side_effect_possible'),decision:c('check'),attempt:c(1),stop:c(false),timedOut:c(false),exhausted:c(false),replay:c(false)}),
    o({effect:e('none','read_only','side_effect_possible','unknown'),decision:c('terminal'),reason:e('stopped','deadline','exhausted','unknown','check_interrupted','unfunded','authority_lost'),replay:c(false)})
  ),
  bridge_context:o({companyId:r('uuid'),agentPrincipal:r('uuid'),executorId:r('uuid'),taskId:r('uuid'),invocationId:r('uuid'),nativeSessionId:r('uuid'),requestId:r('uuid'),homeId:r('uuid'),audiencePartitionId:r('uuid'),disclosureEpoch:r('generation'),leaseGeneration:r('generation')}),
  bridge_result:u(
    o({code:c('ok'),requestId:r('uuid'),operationId:r('uuid'),receiptRef:s()}),
    o({code:c('outcome_unknown'),requestId:r('uuid'),operationId:r('uuid'),readBack:o({kind:c('operation'),operationId:r('uuid'),receiptRef:s()}),retry:c('read_back_same_operation')}),
    o({code:e('authority_denied','authority_stale'),requestId:r('uuid'),retry:c('reauthorize')}),
    o({code:c('conflict'),requestId:r('uuid'),currentRevision:r('generation'),retry:c('refetch')}),
    o({code:e('invalid','not_found','rate_limited','unavailable'),requestId:r('uuid')}, {retryAfterMs:r('generation')}),
    o({code:c('resource_unavailable'),requestId:r('uuid'),reason:e('device_not_registered','placement_unsupported','store_not_available','app_not_connected','agent_not_available','connector_not_connected','not_applicable_run_kind')})
  ),
  ai_capability:o({schemaVersion:c(2),profile:c('atum.company-ai/2'),execution:r('capability'),homePartitioning:c('per_audience'),fundingProfile:c('atum.company-funding/2.2'),recovery:c('peer_turn_resume')}),
  private_capability:o({schemaVersion:c(5),profile:c('atum.company-private-cos/2'),wire:o({header:c('Atum-Company-Wire'),value:c('2')}),execution:r('capability'),fundingProfile:c('atum.company-funding/2.2'),roomType:c('io.atum.assistant'),roomEncrypted:c(false),greetingVersion:c(2),ensureLocale:c(true),purgeAfterDays:c(30),userExport:c(false),retiredIncarnationRestore:c(false)}),
};
export const id = '11111111-1111-4111-8111-111111111111';
export const other = '22222222-2222-4222-8222-222222222222';
export const third = '33333333-3333-4333-8333-333333333333';
const digest='a'.repeat(64);
export const audience={kind:'channel',companyId:id,channelId:other,roomId:'!channel:atum.test',audiencePartitionId:other,disclosureEpoch:1};
export const home={companyId:id,agentPrincipal:other,audiencePartitionId:other,homeId:third,disclosureEpoch:1,generation:3};
export const lease={homeId:third,holderId:other,leaseToken:'l'.repeat(43),leaseGeneration:2,expiresAtMs:9000000};
export const session={homeId:third,threadRootEventId:'$thread',nativeSessionId:other,conversationEpoch:1,profileDigest:digest};
export const capability={profile:'atum.company-agent/1',runtime:'cloud_agent',toolProfile:'peer',promptSchemaSnapshot:'conversation_epoch',deltaStreaming:false};
export const binding={schemaVersion:1,profile:'atum.company-agent/1',owner:{kind:'company',companyId:id},agentPrincipal:other,executorId:third,assignmentEpoch:1,authorityGeneration:3,audience,home,capability};
const slice={fundingReservationId:id,cloudAdmissionReservationId:other,payer:{kind:'company_wallet',companyId:id},ceilingMicroProtons:2000000,computeSeconds:7200,startedAtMs:100000,hardDeadlineMs:7295000,expiresAtMs:7300000,settlementMarginMs:5000,maxRequests:1000,maxConcurrent:8};
const grant={schemaVersion:2,state:'active',grantProfile:'atum.company-ai/2',owner:binding.owner,payer:slice.payer,agentPrincipal:other,executorId:third,taskId:id,invocationId:other,audience,lease,reservationId:other,funding:'company_wallet',slice,alias:'default',model:'nguyet-thuc',effort:'medium',policyDigest:digest,contextBudget:200000,outputBudget:16000,maxTurnMicroProtons:1000000,toolProfile:'peer'};
const privateAudience={kind:'private_pair',companyId:id,memberPrincipal:third,membershipIncarnation:id,roomId:'!private:atum.test',audiencePartitionId:other,disclosureEpoch:1};
const privateGrant={...grant,grantProfile:'atum.company-private-cos/2',audience:privateAudience};
const privateBinding={...binding,audience:privateAudience};
export const clone = x => structuredClone(x);
export function changed(value,path,replacement) { const next=clone(value);const keys=path.split('.');let at=next;for(const k of keys.slice(0,-1)) at=at[k];at[keys.at(-1)]=replacement;return next; }
export const rule=(id,message,op,left,right,extra={})=>({id,message,op,left,right,required:true,...extra});
const nativeRules=[
  ...['owner.companyId','home.companyId'].map((p,i)=>rule(`binding-company-${i}`,'binding','same',p,'audience.companyId')),
  ...['agentPrincipal','audiencePartitionId','disclosureEpoch'].map(p=>rule(`binding-home-${p}`,'binding','same',`home.${p}`,p==='agentPrincipal'?p:`audience.${p}`)),
  rule('commit-home-lease','home.commit','same','home.homeId','lease.homeId'),
  rule('commit-home-session','home.commit','same','home.homeId','session.homeId'),
  rule('commit-cas','home.commit','same','expectedGeneration','home.generation'),
  rule('commit-successor','home.commit','eq','generation',['expectedGeneration'],{offset:1}),
  rule('unknown-operation','bridge.result','same','operationId','readBack.operationId',{when:{path:'code',equals:'outcome_unknown'}}),
];
for (const reason of ['join','leave','rejoin','authority_refresh']) nativeRules.push(rule(`preserve-${reason}`,'home.transition','same','before','after',{when:{path:'reason',equals:reason}}));
for(const field of ['companyId','agentPrincipal']) nativeRules.push(rule(`rotate-${field}`,'home.transition','same',`before.${field}`,`after.${field}`,{when:{path:'reason',equals:'disclosure_change'}}));
for(const field of ['homeId','audiencePartitionId']) nativeRules.push(rule(`rotate-new-${field}`,'home.transition','not_same',`before.${field}`,`after.${field}`,{when:{path:'reason',equals:'disclosure_change'}}));
nativeRules.push(rule('rotate-epoch','home.transition','eq','after.disclosureEpoch',['before.disclosureEpoch'],{offset:1,when:{path:'reason',equals:'disclosure_change'}}));
const fundingRules=[
  ...['owner.companyId','payer.companyId','slice.payer.companyId'].map((p,i)=>rule(`grant-company-${i}`,'grant','same',p,'audience.companyId')),
  rule('grant-admission','grant','same','reservationId','slice.cloudAdmissionReservationId'),
  rule('grant-distinct-reservations','grant','not_same','slice.fundingReservationId','slice.cloudAdmissionReservationId'),
  rule('grant-call-ceiling','grant','le','maxTurnMicroProtons',['slice.ceilingMicroProtons']),
  rule('slice-deadline','grant','le','slice.hardDeadlineMs',['slice.startedAtMs'],{offset:7200000}),
  rule('peer-slice','grant','peer_funded_slice','slice',[]),
  rule('slice-positive-time','grant','le','slice.startedAtMs',['slice.hardDeadlineMs'],{offset:-1}),
  rule('channel-grant-kind','grant','same','audience.kind',c('channel'),{}),
];
// Profile/audience correlation uses conditional equality against a literal field in the schema.
fundingRules.pop();
const commit={schemaVersion:1,operation:'commit',operationId:id,taskId:id,home,lease,expectedGeneration:3,generation:4,manifestKey:'homes/encrypted/version-4',manifestSha256:digest,session};
const fx=(message,value,expect='accept',violation)=>({message,value,expect,...(violation?{violation}:{})});
const nativeFixtures={
  'channel-binding':fx('binding',binding), 'private-binding':fx('binding',privateBinding),
  'binding-cross-company':fx('binding',changed(binding,'owner.companyId',other),'reject','invariant'),
  'binding-cross-home':fx('binding',changed(binding,'home.audiencePartitionId',third),'reject','invariant'),
  'binding-wrong-agent':fx('binding',changed(binding,'home.agentPrincipal',third),'reject','invariant'),
  'binding-stale-disclosure':fx('binding',changed(binding,'home.disclosureEpoch',2),'reject','invariant'),
  'commit':fx('home.commit',commit), 'commit-result':fx('home.commit.result',{schemaVersion:1,code:'ok',operationId:id,homeId:third,generation:4,committedAtMs:1000}),
  'commit-wrong-lease':fx('home.commit',changed(commit,'lease.homeId',id),'reject','invariant'),
  'commit-wrong-session':fx('home.commit',changed(commit,'session.homeId',id),'reject','invariant'),
  'commit-stale-cas':fx('home.commit',changed(commit,'expectedGeneration',2),'reject','invariant'),
  'commit-skip-generation':fx('home.commit',changed(commit,'generation',5),'reject','invariant'),
  'effects':fx('effects',{effect:'side_effect_possible',tools:['board.write'],blind:false}),
  'effect-unknown':fx('effects',{effect:'unknown',tools:[],blind:true}),
  'check':fx('recovery',{effect:'side_effect_possible',decision:'check',attempt:1,stop:false,timedOut:false,exhausted:false,replay:false}),
  'unknown-terminal':fx('recovery',{effect:'unknown',decision:'terminal',reason:'unknown',replay:false}),
  'mutation-rerun-forbidden':fx('recovery',{effect:'side_effect_possible',decision:'requeue',attempt:1,kind:'chat',ageMs:0,stop:false,timedOut:false,exhausted:false},'reject','variant'),
  'double-check-forbidden':fx('recovery',{effect:'side_effect_possible',decision:'check',attempt:2,stop:false,timedOut:false,exhausted:false,replay:false},'reject','variant'),
  'context':fx('bridge.context',{companyId:id,agentPrincipal:other,executorId:third,taskId:id,invocationId:other,nativeSessionId:other,requestId:id,homeId:third,audiencePartitionId:other,disclosureEpoch:1,leaseGeneration:2}),
};
for(const effect of ['none','read_only'])nativeFixtures[`requeue-${effect}`]=fx('recovery',{effect,decision:'requeue',attempt:2,kind:'chat',ageMs:5000,stop:false,timedOut:false,exhausted:false});
for(const reason of ['join','leave','rejoin','authority_refresh']) {
 nativeFixtures[reason]=fx('home.transition',{reason,before:home,after:home,migration:'preserve_authorized_memory'});
 nativeFixtures[`${reason}-wipe`]=fx('home.transition',{reason,before:home,after:{...home,homeId:id},migration:'preserve_authorized_memory'},'reject','invariant');
}
const rotated={...home,homeId:id,audiencePartitionId:third,disclosureEpoch:2,generation:0};
nativeFixtures.rotate=fx('home.transition',{reason:'disclosure_change',before:home,after:rotated,migration:'fenced_authorized_content_only'});
for(const field of ['companyId','agentPrincipal','homeId','audiencePartitionId','disclosureEpoch'])nativeFixtures[`rotate-invalid-${field}`]=fx('home.transition',{reason:'disclosure_change',before:home,after:{...rotated,[field]:['homeId','audiencePartitionId','disclosureEpoch'].includes(field)?home[field]:third},migration:'fenced_authorized_content_only'},'reject','invariant');
nativeFixtures.retired=fx('home.transition',{reason:'incarnation_retired',before:home,after:null,migration:'no_restore'});
const unknown={code:'outcome_unknown',requestId:id,operationId:other,readBack:{kind:'operation',operationId:other,receiptRef:'board/operations/222'},retry:'read_back_same_operation'};
nativeFixtures.unknown=fx('bridge.result',unknown);
nativeFixtures['unknown-new-operation']=fx('bridge.result',changed(unknown,'readBack.operationId',third),'reject','invariant');
for(const code of ['authority_denied','authority_stale'])nativeFixtures[code]=fx('bridge.result',{code,requestId:id,retry:'reauthorize'});
nativeFixtures.conflict=fx('bridge.result',{code:'conflict',requestId:id,currentRevision:9,retry:'refetch'});
nativeFixtures.ok=fx('bridge.result',{code:'ok',requestId:id,operationId:other,receiptRef:'board/operations/222'});
for(const code of ['invalid','not_found','rate_limited','unavailable'])nativeFixtures[code]=fx('bridge.result',{code,requestId:id});
nativeFixtures.resource=fx('bridge.result',{code:'resource_unavailable',requestId:id,reason:'placement_unsupported'});
nativeFixtures['private-error-body']=fx('bridge.result',{code:'authority_denied',requestId:id,retry:'reauthorize',body:'private bytes'},'reject','variant');
// Each exported message is mapped to the actual generated Zod schema in the seam suite.
export const nativePacks=[
 {name:'company-agent',version:1,exports:{binding:'CompanyAgentBinding','home.commit':'CompanyAgentHomeCommit','home.commit.result':'CompanyAgentHomeCommitResult','home.transition':'CompanyAgentHomeTransition',effects:'CompanyAgentEffects',recovery:'CompanyAgentRecovery','bridge.context':'CompanyAgentBridgeContext','bridge.result':'CompanyAgentBridgeResult'},messages:{binding:'binding','home.commit':'home_commit','home.commit.result':'home_commit_result','home.transition':'home_transition',effects:'effects',recovery:'recovery','bridge.context':'bridge_context','bridge.result':'bridge_result'},fixtures:nativeFixtures,rules:nativeRules},
 {name:'company-funding',version:'2.2',base:'v2.1',exports:{grant:'CompanyNativeModelGrant'},messages:{grant:'grant'},fixtures:{channel:fx('grant',grant),private:fx('grant',privateGrant)},rules:fundingRules},
 {name:'company-ai',version:2,base:'v1.1',exports:{capability:'CompanyAICapabilityV2',dispatch:'CompanyAIDispatchV2'},messages:{capability:'ai_capability',dispatch:'dispatch'},fixtures:{capability:fx('capability',{schemaVersion:2,profile:'atum.company-ai/2',execution:capability,homePartitioning:'per_audience',fundingProfile:'atum.company-funding/2.2',recovery:'peer_turn_resume'}),dispatch:fx('dispatch',{schemaVersion:2,state:'dispatched',modelToken:'t'.repeat(43),binding,taskId:id,invocationId:other,grant,session})},rules:[]},
 {name:'company-private-cos',version:2,base:'v1.3',exports:{capability:'CompanyPrivateCosCapabilityV2',dispatch:'CompanyPrivateCosDispatchV2'},messages:{capability:'private_capability',dispatch:'dispatch'},fixtures:{capability:fx('capability',{schemaVersion:5,profile:'atum.company-private-cos/2',wire:{header:'Atum-Company-Wire',value:'2'},execution:capability,fundingProfile:'atum.company-funding/2.2',roomType:'io.atum.assistant',roomEncrypted:false,greetingVersion:2,ensureLocale:true,purgeAfterDays:30,userExport:false,retiredIncarnationRestore:false}),dispatch:fx('dispatch',{schemaVersion:2,state:'dispatched',modelToken:'t'.repeat(43),binding:privateBinding,taskId:id,invocationId:other,grant:privateGrant,session})},rules:[]},
];
// All grant constraints are also enforced inside dispatch; no shallow acceptance of nested grants.
for(const p of nativePacks.slice(2)) {
 const expected=p.name==='company-ai'?'channel':'private_pair';
 const grantType=clone(types.grant);grantType.required.grantProfile=c(`atum.${p.name}/2`);
 const aud=clone(types.audience.anyOf[expected==='channel'?0:1]);
 p.overrides={grant:grantType,audience:aud};
 const prefixRule=(rule,prefix,message)=>({...rule,id:`${prefix}-${rule.id}`,message,left:`${prefix}.${rule.left}`,right:Array.isArray(rule.right)?rule.right.map(x=>`${prefix}.${x}`):`${prefix}.${rule.right}`});
 p.rules=[...fundingRules.map(x=>prefixRule(x,'grant','dispatch')),...nativeRules.filter(x=>x.message==='binding').map(x=>prefixRule(x,'binding','dispatch')),
 ...['taskId','invocationId'].map(k=>rule(`dispatch-${k}`,'dispatch','same',k,`grant.${k}`)),
 rule('dispatch-audience','dispatch','same','binding.audience','grant.audience'),rule('dispatch-home','dispatch','same','binding.home.homeId','session.homeId'),rule('dispatch-session-lease','dispatch','same','session.homeId','grant.lease.homeId'),
 rule('dispatch-agent','dispatch','same','binding.agentPrincipal','grant.agentPrincipal'),rule('dispatch-executor','dispatch','same','binding.executorId','grant.executorId')];
 const value=p.fixtures.dispatch.value;
 for(const [path,replacement] of [['taskId',third],['invocationId',third],['session.homeId',id],['grant.audience.companyId',other],['grant.agentPrincipal',third],['grant.executorId',id]])p.fixtures[`dispatch-invalid-${path.replaceAll('.','-')}`]=fx('dispatch',changed(value,path,replacement),'reject','invariant');
}
const fund=nativePacks[1];
for(const [path,value] of [['owner.companyId',other],['payer.companyId',other],['slice.payer.companyId',other],['reservationId',id],['slice.fundingReservationId',other],['maxTurnMicroProtons',3000000],['slice.hardDeadlineMs',7400000],['slice.expiresAtMs',7299000],['slice.startedAtMs',7300000],['slice.settlementMarginMs',70000]]) fund.fixtures[`invalid-${path.replaceAll('.','-')}`]=fx('grant',changed(grant,path,value),'reject','invariant');
fund.fixtures['short-compute']=fx('grant',changed(changed(changed(grant,'slice.computeSeconds',60),'slice.expiresAtMs',160000),'slice.hardDeadlineMs',155000));
fund.fixtures['early-server-expiry']=fx('grant',changed(changed(grant,'slice.expiresAtMs',120000),'slice.hardDeadlineMs',115000));
fund.fixtures['long-compute-hard-cap']=
fx('grant',changed(changed(changed(grant,'slice.computeSeconds',86400),'slice.expiresAtMs',86500000),'slice.hardDeadlineMs',7295000));
fund.fixtures['compute-window-overrun']=fx('grant',changed(grant,'slice.computeSeconds',1),'reject','invariant');
fund.fixtures.renewable=fx('grant',{...grant,renewableSegments:true},'reject','forbidden_field');
fund.fixtures.personal=fx('grant',{...grant,ownerUserId:third},'reject','forbidden_field');
// A discriminator-correlated union for the funding pack too.
fund.overrides={grant:u(o({...types.grant.required,grantProfile:c('atum.company-ai/2'),audience:types.audience.anyOf[0]}),o({...types.grant.required,grantProfile:c('atum.company-private-cos/2'),audience:types.audience.anyOf[1]}))};
fund.fixtures['profile-scope-mismatch']=fx('grant',{...grant,audience:privateAudience},'reject','variant');
// Requeue bounds are peer age windows, not the old dispatch-never-continues rule.
const recovery=types.recovery.anyOf[0];
recovery.required.kind=c('chat');recovery.required.ageMs={type:'integer',min:0,max:1799999};
const readOnly=clone(recovery); readOnly.required.effect=c('read_only'); readOnly.required.attempt.max=2; readOnly.required.ageMs=r('counter'); recovery.required.effect=c('none');
const occurrence=clone(recovery);occurrence.required.kind=c('occurrence');occurrence.required.ageMs.max=299999;
const readOnlyOccurrence=clone(readOnly); readOnlyOccurrence.required.kind=c('occurrence'); readOnlyOccurrence.required.ageMs=r('counter');
types.recovery.anyOf.splice(1,0,occurrence,readOnly,readOnlyOccurrence);
nativeFixtures['age-exhausted']=fx('recovery',{effect:'none',decision:'requeue',attempt:1,kind:'chat',ageMs:1800000,stop:false,timedOut:false,exhausted:false},'reject','variant');
export function compile(schema,prefix) {
 if ('ref' in schema)return `${prefix}${schema.ref}Schema`;
 if ('const' in schema)return schema.const===null?'z.null()':`z.literal(${JSON.stringify(schema.const)})`;
 if ('enum' in schema)return `z.enum(${JSON.stringify(schema.enum)})`;
 if ('anyOf' in schema)return `z.union([${schema.anyOf.map(x=>compile(x,prefix)).join(', ')}])`;
 if(schema.type==='object')return `z.object({${Object.entries(schema.required??{}).map(([k,v])=>`${JSON.stringify(k)}: ${compile(v,prefix)}`).concat(Object.entries(schema.optional??{}).map(([k,v])=>`${JSON.stringify(k)}: ${compile(v,prefix)}.optional()`)).join(', ')}}).strict()`;
 if(schema.type==='array')return `z.array(${compile(schema.items,prefix)}).min(${schema.min??0}).max(${schema.max})`+(schema.unique?`.refine(values => new Set(values.map(value => JSON.stringify(value))).size === values.length, 'unique')`:'');
 if(schema.type==='boolean')return 'z.boolean()'; if(schema.type==='null')return 'z.null()';
 if(schema.type==='integer')return `z.number().int().min(${schema.min}).max(${schema.max})`;
 return `z.string().min(${schema.min??0}).max(${schema.max})`+(schema.pattern?`.regex(new RegExp(${JSON.stringify('^(?:'+schema.pattern+')$')}, 'u'))`:'');
}
export function refine(rules) {
 if(!rules.length)return '';
 const path=p=>`field(value, ${JSON.stringify(p)})`;
 return '.superRefine((value, ctx) => {\n'+rules.map(x=>{
 if(x.op==='peer_funded_slice')return `  if (!peerFundedSlice(${path(x.left)})) ctx.addIssue({code: 'custom', message: ${JSON.stringify(x.id)}});`;
 const left=path(x.left),right=Array.isArray(x.right)?x.right.map(p=>`Number(${path(p)})`).join(' + ')+(x.offset?` + (${x.offset})`:''):path(x.right);
 const valid=x.op==='same'?`JSON.stringify(${left}) === JSON.stringify(${right})`:x.op==='not_same'?`JSON.stringify(${left}) !== JSON.stringify(${right})`:`Number(${left}) ${x.op==='eq'?'===':'<='} (${right})`;
 return `  if (${x.when?`${path(x.when.path)} === ${JSON.stringify(x.when.equals)} && `:''}!(${valid})) ctx.addIssue({code: 'custom', message: ${JSON.stringify(x.id)}});`;
 }).join('\n')+'\n})';
}
export function makePack(p,readme) {
 const dir=`spec/${p.name}/v${p.version}`;
 const allTypes={...types,...p.overrides}; const used=new Set(); const walk=x=>{if(!x||typeof x!=='object')return;if(x.ref&&!used.has(x.ref)){used.add(x.ref);walk(allTypes[x.ref]);}for(const [key,v] of Object.entries(x))if(key!=='ref')walk(v);};for(const type of Object.values(p.messages))walk(r(type)); const localTypes=Object.fromEntries(Object.entries(allTypes).filter(([name])=>used.has(name)));
 const entries=Object.entries(p.fixtures).map(([name,x])=>({file:`fixtures/${name}.json`,message:x.message,expect:x.expect,...(x.violation?{violation:x.violation}:{})})).sort((x,y)=>x.file<y.file?-1:1);
 const contract={contract_id:`atum.${p.name}`,version:p.version,status:'frozen',protocol_release:'0.8.2',pack_files:['README.md','contract.json',...entries.map(x=>x.file)].sort(),providers:['Atum platform company authority'],consumers:['cloud-controller','desktop','native Hermes bridge'],...(p.base?{base:{contract:`atum.${p.name}/${p.base.slice(1)}`,path:`spec/${p.name}/${p.base}`,sha256:readFileSync(resolve(root,`spec/${p.name}/${p.base}/PINNED-SHA256`),'utf8').trim(),rule:Number.isInteger(p.version)?'new major; predecessor recovery only; never downgrade a new native turn':'focused additive minor; predecessor messages and bytes unchanged'}}:{}),selection:p.selection??{profile:`atum.${p.name}/${p.version}`,unsupported:'update_required; never silently downgrade'},types:localTypes,directions:p.directions??{authority:{from:'authenticated platform authority',to:'bound controller',forbidden_fields:['ownerUserId','personalWallet','renewableSegments']}},messages:Object.fromEntries(Object.entries(p.messages).map(([k,v])=>[k,{direction:p.messageDirections?.[k]??'authority',schema:r(v),runtime_schema:`${p.exports[k]}Schema`}])),invariants:p.rules??[],fixtures:entries,...p.metadata};
 write(`${dir}/README.md`,readme);write(`${dir}/contract.json`,json(contract));
 for(const [name,x]of Object.entries(p.fixtures))write(`${dir}/fixtures/${name}.json`,JSON.stringify(x.value)+'\n');
 const hash=createHash('sha256');
 for(const file of contract.pack_files){const body=Buffer.from(file==='README.md'?readme:file==='contract.json'?json(contract):JSON.stringify(p.fixtures[file.slice(9,-5)].value)+'\n');const name=Buffer.from(file),nl=Buffer.alloc(4),bl=Buffer.alloc(8);nl.writeUInt32BE(name.length);bl.writeBigUInt64BE(BigInt(body.length));hash.update(nl).update(name).update(bl).update(body);}
 write(`${dir}/PINNED-SHA256`,hash.digest('hex')+'\n');
 return contract;
}
export const helper=`function peerFundedSlice(value: unknown): boolean {
  if (!value || typeof value !== 'object') return false;
  const v = value as Record<string, number>;
  const start=v.startedAtMs!, expiry=v.expiresAtMs!, compute=v.computeSeconds!, margin=v.settlementMarginMs!, hard=v.hardDeadlineMs!;
  return [start,expiry,compute,margin,hard].every(Number.isSafeInteger)
    && compute >= 1 && compute <= 86400 && margin >= 1
    && Number.isSafeInteger(start + compute * 1000) && Number.isSafeInteger(start + 7200000)
    && expiry <= start + compute * 1000
    && hard === Math.min(expiry, start + 7200000) - margin && hard > start;
}
function field(value: unknown, path: string): unknown {\n  return path.split('.').reduce<unknown>((at, key) => at !== null && typeof at === 'object' ? (at as Record<string, unknown>)[key] : undefined, value);\n}\n`;

// Peer read-only retries use the count fence, not the none-effect age window.
// Native controller request envelopes; credentials are transport-only and never archived.
types.home_lease_request=u(
 o({schemaVersion:c(1),operation:c('acquire'),requestId:r('uuid'),home:r('home'),holderId:r('uuid')}),
 o({schemaVersion:c(1),operation:e('renew','release'),requestId:r('uuid'),home:r('home'),lease:r('home_lease')})
);
types.home_lease_result=u(o({schemaVersion:c(1),state:c('held'),lease:r('home_lease')}),o({schemaVersion:c(1),state:c('free'),homeId:r('uuid')}));
const turnBase={schemaVersion:c(2),taskId:r('uuid'),invocationId:r('uuid'),lease:r('home_lease')};
types.turn_request=u(
 o({...turnBase,operation:e('claim','dispatch','result')}),
 o({...turnBase,operation:c('complete'),outcome:e('answered','stopped','failed','uncertain'),effects:r('effects'),modelChargedMicroProtons:r('counter'),computeMilliseconds:r('counter')}),
 o({...turnBase,operation:e('requeue','check'),effects:r('effects'),recovery:r('recovery')})
);

types.home_read=o({schemaVersion:c(1),operation:c('home'),home:r('home'),lease:r('home_lease')});
types.home_pointer=u(
 o({schemaVersion:c(1),state:c('empty'),home:o({...types.home.required,generation:c(0)}),manifest:n}),
 o({schemaVersion:c(1),state:c('committed'),home:o({...types.home.required,generation:r('generation')}),manifest:o({key:s(),sha256:r('digest'),committedAtMs:r('generation')})})
);
const native=nativePacks[0];
Object.assign(native.messages,{'home.lease.request':'home_lease_request','home.lease.result':'home_lease_result','turn.request':'turn_request','home.read':'home_read','home.pointer':'home_pointer'});
Object.assign(native.exports,{'home.lease.request':'CompanyAgentHomeLeaseRequest','home.lease.result':'CompanyAgentHomeLeaseResult','turn.request':'CompanyAgentTurnRequest','home.read':'CompanyAgentHomeRead','home.pointer':'CompanyAgentHomePointer'});
native.rules.push(
 rule('read-home','home.read','same','home.homeId','lease.homeId'),
 rule('renew-home','home.lease.request','same','home.homeId','lease.homeId',{when:{path:'operation',equals:'renew'}}),
 rule('release-home','home.lease.request','same','home.homeId','lease.homeId',{when:{path:'operation',equals:'release'}}),
 rule('requeue-effects','turn.request','same','effects.effect','recovery.effect',{when:{path:'operation',equals:'requeue'}}),
 rule('check-effects','turn.request','same','effects.effect','recovery.effect',{when:{path:'operation',equals:'check'}})
);
Object.assign(native.fixtures,{
 'home-read':fx('home.read',{schemaVersion:1,operation:'home',home,lease}),
 'home-empty':fx('home.pointer',{schemaVersion:1,state:'empty',home:{...home,generation:0},manifest:null}),
 'home-committed':fx('home.pointer',{schemaVersion:1,state:'committed',home,manifest:{key:'homes/encrypted/version-3',sha256:digest,committedAtMs:999}}),
 'home-empty-has-state':fx('home.pointer',{schemaVersion:1,state:'empty',home,manifest:null},'reject','variant'),
 'home-read-wrong-lease':fx('home.read',{schemaVersion:1,operation:'home',home,lease:{...lease,homeId:id}},'reject','invariant'),
 'lease-acquire':fx('home.lease.request',{schemaVersion:1,operation:'acquire',requestId:id,home,holderId:other}),
 'lease-renew':fx('home.lease.request',{schemaVersion:1,operation:'renew',requestId:id,home,lease}),
 'lease-renew-wrong-home':fx('home.lease.request',{schemaVersion:1,operation:'renew',requestId:id,home,lease:{...lease,homeId:id}},'reject','invariant'),
 'lease-held':fx('home.lease.result',{schemaVersion:1,state:'held',lease}),
 'lease-free':fx('home.lease.result',{schemaVersion:1,state:'free',homeId:third}),
 'turn-dispatch':fx('turn.request',{schemaVersion:2,operation:'dispatch',taskId:id,invocationId:other,lease}),
 'turn-complete':fx('turn.request',{schemaVersion:2,operation:'complete',taskId:id,invocationId:other,lease,outcome:'answered',effects:{effect:'read_only',tools:[],blind:false},modelChargedMicroProtons:100,computeMilliseconds:1000}),
});

if(process.argv[1]===fileURLToPath(import.meta.url)) {
 let ts='// Generated by spec/company-agent/author-native.mjs. Edit the author, then regenerate.\nimport { z } from "zod";\n'+helper;
 for(const [i,p]of nativePacks.entries()){
  const prefix=`N${i}_`;
  const pack=makePack(p,readFileSync(resolve(root,`spec/company-agent/readme-${p.name}.md`),'utf8'));
  for(const [name,schema]of Object.entries(pack.types))ts+=`const ${prefix}${name}Schema = ${compile(schema,prefix)};\n`;
  for(const [name,type]of Object.entries(p.messages))ts+=`export const ${p.exports[name]}Schema = ${prefix}${type}Schema${refine((p.rules??[]).filter(x=>x.message===name))};\nexport type ${p.exports[name]} = z.infer<typeof ${p.exports[name]}Schema>;\n`;

 }
 ts+='export const COMPANY_AGENT_PROFILE = "atum.company-agent/1" as const;\nexport const COMPANY_AI_NATIVE_PROFILE = "atum.company-ai/2" as const;\nexport const COMPANY_PRIVATE_COS_NATIVE_PROFILE = "atum.company-private-cos/2" as const;\nexport const COMPANY_FUNDING_NATIVE_PROFILE = "atum.company-funding/2.2" as const;\n';
 write('packages/protocol/src/company-agent.ts',ts);
}
