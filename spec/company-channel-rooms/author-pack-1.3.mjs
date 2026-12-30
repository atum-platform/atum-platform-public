import { createHash } from 'node:crypto'
import { existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from 'node:fs'
import { dirname, join, relative } from 'node:path'
import { fileURLToPath } from 'node:url'

const here=dirname(fileURLToPath(import.meta.url)),targetDir=join(here,'v1.3'),baseDir=join(here,'v1.2')
const check=process.argv.includes('--check'),json=value=>`${JSON.stringify(value,null,2)}\n`,cmp=(a,b)=>a<b?-1:a>b?1:0
const digest=files=>{const hash=createHash('sha256');for(const[name,body]of files){const path=Buffer.from(name),pl=Buffer.alloc(4),bl=Buffer.alloc(8);pl.writeUInt32BE(path.length);bl.writeBigUInt64BE(BigInt(body.length));hash.update(pl).update(path).update(bl).update(body)}return hash.digest('hex')}
const ref=name=>({ref:name}),constant=value=>({const:value}),enumOf=values=>({enum:values}),integer=(min,max)=>({type:'integer',min,max})
const object=(required,optional)=>({type:'object',required,...(optional?{optional}:{})}),array=(items,min,max,unique=false)=>({type:'array',items,min,max,...(unique?{unique:true}:{})}),oneOf=(...values)=>({anyOf:values})
const basePin=readFileSync(join(baseDir,'PINNED-SHA256'),'utf8').trim(),base=JSON.parse(readFileSync(join(baseDir,'contract.json'),'utf8'))
if(base.version!=='1.2'||basePin!==digest(base.pack_files.map(file=>[file,readFileSync(join(baseDir,file))])))throw Error('room 1.2 base not pinned')

const types={
  uuid:{type:'string',min:36,max:36,pattern:'[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}'},
  digest:{type:'string',min:64,max:64,pattern:'[0-9a-f]{64}'},generation:integer(1,9007199254740991),revision:integer(0,9007199254740991),
  member_ref:{type:'string',min:43,max:43,pattern:'[A-Za-z0-9_-]{43}'},principal:ref('uuid'),
  user_id:{type:'string',min:4,max:512,pattern:'@[!-9;-~]{1,255}:[!-~]{1,255}'},
  avatar_uri:{type:'string',min:9,max:518,pattern:'mxc://[A-Za-z0-9._-]{1,255}/[A-Za-z0-9_-]{1,255}'},
  channel_target:object({kind:constant('channel'),channelId:ref('uuid')}),
  conversation_target:object({kind:constant('conversation'),conversationId:ref('uuid'),conversationKind:enumOf(['dm','group_dm']),participantSetDigest:ref('digest')}),
  target:oneOf(ref('channel_target'),ref('conversation_target')),
  recipient:object({memberRef:ref('member_ref'),admissionEpoch:ref('generation'),admissionGeneration:ref('generation'),principal:ref('principal'),userId:ref('user_id')}),
  exclusion:object({memberRef:ref('member_ref'),admissionEpoch:ref('generation'),reason:enumOf(['left','removed','company_removed','epoch_changed'])},{principal:ref('principal'),userId:ref('user_id')}),
  unresolved:object({memberRef:ref('member_ref'),admissionEpoch:ref('generation'),reason:enumOf(['missing_matrix_mapping','invitation_uncertain'])}),
  possible_grant:object({memberRef:ref('member_ref'),admissionEpoch:ref('generation'),source:enumOf(['acknowledged','issued','uncertain']),userId:ref('user_id')},{principal:ref('principal')}),
  metadata_none:object({displayName:{type:'string',min:1,max:80},topic:{type:'string',min:0,max:250},posting:enumOf(['enabled','archived_read_only','participant_read_only']),metadataRevision:ref('generation'),avatarUri:constant(null),avatarRevision:constant(0)}),
  metadata_avatar:object({displayName:{type:'string',min:1,max:80},topic:{type:'string',min:0,max:250},posting:enumOf(['enabled','archived_read_only']),metadataRevision:ref('generation'),avatarUri:ref('avatar_uri'),avatarRevision:ref('generation')}),
  metadata:oneOf(ref('metadata_none'),ref('metadata_avatar')),
  plan_request:object({schemaVersion:constant(4),companyId:ref('uuid'),target:ref('target'),assignmentEpoch:ref('generation')}),
  channel_plan_response:object({schemaVersion:constant(4),companyId:ref('uuid'),target:ref('channel_target'),companyGeneration:ref('generation'),targetGeneration:ref('generation'),planGeneration:ref('generation'),desiredRecipients:array(ref('recipient'),0,100,true),exclusions:array(ref('exclusion'),0,100,true),unresolvedAdmissions:array(ref('unresolved'),0,100,true),possibleGrants:array(ref('possible_grant'),0,200,true),action:enumOf(['reconcile','archive','restore']),metadata:ref('metadata')}),
  conversation_plan_response:object({schemaVersion:constant(4),companyId:ref('uuid'),target:ref('conversation_target'),companyGeneration:ref('generation'),targetGeneration:ref('generation'),planGeneration:ref('generation'),desiredRecipients:array(ref('recipient'),0,100,true),exclusions:array(ref('exclusion'),0,100,true),unresolvedAdmissions:array(ref('unresolved'),0,100,true),possibleGrants:array(ref('possible_grant'),0,200,true),action:enumOf(['reconcile','archive','restore']),metadata:ref('metadata_none')}),
  plan_response:oneOf(ref('channel_plan_response'),ref('conversation_plan_response')),
  reconcile_request:object({schemaVersion:constant(4),companyId:ref('uuid'),target:ref('target'),planGeneration:ref('generation'),invitedMemberRefs:array(ref('member_ref'),0,100,true),bannedMemberRefs:array(ref('member_ref'),0,100,true),witnessedPossibleGrantUserIds:array(ref('user_id'),0,200,true),metadataRevision:ref('generation'),avatarRevision:ref('revision'),policyWitness:ref('digest')}),
  reconcile_response:object({schemaVersion:constant(4),companyId:ref('uuid'),target:ref('target'),planGeneration:ref('generation'),state:enumOf(['pending','complete']),remainingUnresolved:integer(0,100)}),
}
const directions={manager_to_platform:{from:'assigned fenced manager',to:'Atum platform',forbidden_fields:['credential','custody*','sessionSecret']},platform_to_manager:{from:'Atum platform',to:'assigned fenced manager',forbidden_fields:['credential','custody*','sessionSecret']}}
const messages={'room-target-plan.request':{direction:'manager_to_platform',schema:ref('plan_request')},'room-target-plan.response':{direction:'platform_to_manager',schema:ref('plan_response')},'room-target-reconciled.request':{direction:'manager_to_platform',schema:ref('reconcile_request')},'room-target-reconciled.response':{direction:'platform_to_manager',schema:ref('reconcile_response')}}
const id=n=>`15300000-0000-4000-8000-${n.toString(16).padStart(12,'0')}`,mr=n=>Buffer.alloc(32,n).toString('base64url'),uid=n=>`@p${n}:matrix.atum.app`
const companyId=id(1),channelId=id(2),conversationId=id(3),principal=id(4),memberRef=mr(1),policyWitness='a'.repeat(64)
const channelTarget={kind:'channel',channelId},conversationTarget={kind:'conversation',conversationId,conversationKind:'dm',participantSetDigest:'b'.repeat(64)}
const basePlan=(target,metadata)=>({schemaVersion:4,companyId,target,companyGeneration:5,targetGeneration:2,planGeneration:2,desiredRecipients:[{memberRef,admissionEpoch:1,admissionGeneration:1,principal,userId:uid(1)}],exclusions:[],unresolvedAdmissions:[],possibleGrants:[],action:'reconcile',metadata})
const channelMetadata={displayName:'chung',topic:'Team description',posting:'enabled',metadataRevision:2,avatarUri:'mxc://matrix.atum.app/company-logo',avatarRevision:3}
const conversationMetadata={displayName:'Direct message',topic:'',posting:'enabled',metadataRevision:2,avatarUri:null,avatarRevision:0}
const reconcile={schemaVersion:4,companyId,target:channelTarget,planGeneration:2,invitedMemberRefs:[memberRef],bannedMemberRefs:[],witnessedPossibleGrantUserIds:[],metadataRevision:2,avatarRevision:3,policyWitness}
const M=(message,expect,value,violation)=>({message,expect,value,...(violation?{violation}:{})})
const fixtures={
  'fixtures/channel-plan.request.json':M('room-target-plan.request','accept',{schemaVersion:4,companyId,target:channelTarget,assignmentEpoch:1}),
  'fixtures/channel-plan.response.json':M('room-target-plan.response','accept',basePlan(channelTarget,channelMetadata)),
  'fixtures/channel-plan-missing-avatar.response.json':M('room-target-plan.response','reject',basePlan(channelTarget,{...channelMetadata,avatarUri:undefined}),'variant'),
  'fixtures/channel-plan-http-avatar.response.json':M('room-target-plan.response','reject',basePlan(channelTarget,{...channelMetadata,avatarUri:'https://cdn.atum.app/logo.png'}),'variant'),
  'fixtures/channel-plan-zero-avatar-revision.response.json':M('room-target-plan.response','reject',basePlan(channelTarget,{...channelMetadata,avatarRevision:0}),'variant'),
  'fixtures/channel-reconciled.request.json':M('room-target-reconciled.request','accept',reconcile),
  'fixtures/channel-reconciled.response.json':M('room-target-reconciled.response','accept',{schemaVersion:4,companyId,target:channelTarget,planGeneration:2,state:'complete',remainingUnresolved:0}),
  'fixtures/conversation-plan.response.json':M('room-target-plan.response','accept',basePlan(conversationTarget,conversationMetadata)),
  'fixtures/conversation-company-avatar.response.json':M('room-target-plan.response','reject',basePlan(conversationTarget,{...conversationMetadata,avatarUri:channelMetadata.avatarUri,avatarRevision:3}),'variant'),
}
function pack(){
  const entries=Object.entries(fixtures).map(([file,f])=>({file,message:f.message,expect:f.expect,...(f.violation?{violation:f.violation}:{})})).sort((a,b)=>cmp(a.file,b.file))
  const contract={contract_id:'atum.company-channel-rooms',version:'1.3',status:'frozen',pack_files:['README.md','contract.json',...entries.map(e=>e.file)].sort(cmp),row:'manager-applied company channel avatars',providers:['Atum platform room authority'],consumers:['fenced hosted Matrix room manager'],base:{contract:'atum.company-channel-rooms/1.2',path:'spec/company-channel-rooms/v1.2',kind:'pack',sha256:basePin,rule:'additive negotiated successor; 1.2 remains frozen'},plan:{schemaVersion:4,old_managers:'continue on exact 1.2',channel:'durable company avatar URI/revision',conversation:'avatar null/revision zero'},reconciliation:{write:'manager writes m.room.avatar only for channel targets',order:'write and read back Matrix state before acknowledging avatarRevision',stale:'rejected and left pending'},space:{state:'no current Matrix company m.space lifecycle',default_channel:'ordinary work scan includes #chung'},types,directions,messages,fixtures:entries}
  const readme=readFileSync(join(here,'readme-1.3.md'),'utf8').replaceAll('{{BASE_PIN}}',basePin),files=new Map([['README.md',Buffer.from(readme)],['contract.json',Buffer.from(json(contract))]])
  for(const[file,f]of Object.entries(fixtures))files.set(file,Buffer.from(json(f.value)))
  return files
}
function walk(dir){if(!existsSync(dir))return[];return readdirSync(dir,{withFileTypes:true}).flatMap(entry=>{const path=join(dir,entry.name);return entry.isDirectory()?walk(path):[relative(targetDir,path).split('\\').join('/')]})}
const files=pack(),ordered=[...files.entries()].sort(([a],[b])=>cmp(a,b)),expected=new Map([...ordered,['PINNED-SHA256',Buffer.from(`${digest(ordered)}\n`)]])
let failed=false
for(const[file,body]of expected){const path=join(targetDir,file);if(check){if(!existsSync(path)||!readFileSync(path).equals(body)){console.error(`drift: ${file}`);failed=true}}else{mkdirSync(dirname(path),{recursive:true});writeFileSync(path,body)}}
for(const file of walk(targetDir))if(!expected.has(file)){console.error(`unexpected file: ${file}`);failed=true}
if(failed)process.exitCode=1;else console.log(`${check?'checked':'wrote'} atum.company-channel-rooms/1.3 sha256=${expected.get('PINNED-SHA256').toString().trim()}`)
