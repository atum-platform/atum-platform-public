// S0.D focused additive packs; native S0.N pins are never rewritten here.
import {createHash} from 'node:crypto';
import {readFileSync,writeFileSync} from 'node:fs';
import {fileURLToPath} from 'node:url';
import {resolve,dirname} from 'node:path';
import {types,c,e,r,o,a,s,u,n,b,id,other,third,home,lease,audience,session,clone,changed,rule,makePack,compile,refine,helper} from './author-native.mjs';
const root=resolve(dirname(fileURLToPath(import.meta.url)),'../..');
const check=process.argv.includes('--check');
const json=x=>JSON.stringify(x,null,2)+'\n';
const fx=(message,value,expect='accept',violation)=>({message,value,expect,...(violation?{violation}:{})});
const digest='a'.repeat(64);
const nativeContext={companyId:id,agentPrincipal:other,executorId:third,taskId:id,invocationId:other,nativeSessionId:other,requestId:id,homeId:third,audiencePartitionId:other,disclosureEpoch:1,leaseGeneration:2};
const dest={kind:'channel',companyId:id,channelId:other,roomId:'!channel:atum.test',threadRootEventId:'$thread',audienceGeneration:3};
Object.assign(types,{
 domain:e('board','chats','files','brain','directory','routines','agent_tasks','computer'),
 destination:u(
  o({kind:c('channel'),companyId:r('uuid'),channelId:r('uuid'),roomId:r('room_id'),threadRootEventId:u(r('event_id'),n),audienceGeneration:r('generation')}),
  o({kind:c('company'),companyId:r('uuid'),audienceGeneration:r('generation')}),
  o({kind:c('project'),companyId:r('uuid'),projectId:r('uuid'),audienceGeneration:r('generation')}),
  o({kind:c('conversation'),companyId:r('uuid'),conversationId:r('uuid'),roomId:r('room_id'),threadRootEventId:u(r('event_id'),n),audienceGeneration:r('generation')})
 ),
 actor:u(
  o({kind:c('company_service'),companyId:r('uuid'),agentPrincipal:r('uuid')}),
  o({kind:c('member_delegate'),companyId:r('uuid'),agentPrincipal:r('uuid'),memberPrincipal:r('uuid'),membershipIncarnation:r('uuid')})
 ),
 authority_request:o({schemaVersion:c(1),operation:c('authorize'),context:r('bridge_context'),domain:r('domain'),destination:r('destination'),access:e('read','write')}),
 authority:o({schemaVersion:c(1),authorityId:r('uuid'),context:r('bridge_context'),actor:r('actor'),domain:r('domain'),destination:r('destination'),access:e('read','write'),authorityGeneration:r('generation'),expiresAtMs:r('generation')}),
 shared_record:o({schemaVersion:c(1),operationId:r('uuid'),taskId:r('uuid'),companyId:r('uuid'),actor:r('actor'),destination:r('destination'),domain:e('board','chats','files','brain'),objectId:s(),revision:r('generation'),contentSha256:r('digest'),retention:c('company_shared'),pairErase:c('exclude'),auditRetention:c('company'),createdAtMs:r('generation')}),
 receipt_query:o({schemaVersion:c(1),context:r('bridge_context'),authorityId:r('uuid'),operationId:r('uuid')}),
 receipt_result:u(o({code:c('found'),operationId:r('uuid'),record:r('shared_record')}),o({code:c('absent'),operationId:r('uuid'),absence:c('authoritatively_proven')}),r('bridge_result')),
 domain_context:o({context:r('bridge_context'),authorityId:r('uuid'),operationId:r('uuid')}),
});
const authority={schemaVersion:1,authorityId:third,context:nativeContext,actor:{kind:'company_service',companyId:id,agentPrincipal:other},domain:'board',destination:dest,access:'write',authorityGeneration:3,expiresAtMs:9000000};
const delegate={...authority,actor:{kind:'member_delegate',companyId:id,agentPrincipal:other,memberPrincipal:third,membershipIncarnation:id}};
const record={schemaVersion:1,operationId:other,taskId:id,companyId:id,actor:delegate.actor,destination:dest,domain:'board',objectId:third,revision:4,contentSha256:digest,retention:'company_shared',pairErase:'exclude',auditRetention:'company',createdAtMs:1000};
const baseRequest={schemaVersion:1,context:nativeContext,authorityId:third,operationId:other};
const commonRules=msg=>[
 rule(`${msg}-company`,msg,'same','context.companyId','actor.companyId'),
 rule(`${msg}-destination`,msg,'same','context.companyId','destination.companyId'),
 rule(`${msg}-agent`,msg,'same','context.agentPrincipal','actor.agentPrincipal'),
];
const packs=[{
 name:'company-agent',version:'1.1',base:'v1',exports:{'authority.request':'CompanyAgentAuthorityRequest','authority.response':'CompanyAgentAuthority','shared.record':'CompanyAgentSharedRecord','receipt.request':'CompanyAgentReceiptRequest','receipt.response':'CompanyAgentReceiptResult'},messages:{'authority.request':'authority_request','authority.response':'authority','shared.record':'shared_record','receipt.request':'receipt_query','receipt.response':'receipt_result'},fixtures:{
 'authorize':fx('authority.request',{schemaVersion:1,operation:'authorize',context:nativeContext,domain:'board',destination:dest,access:'write'}),
 'service':fx('authority.response',authority),'delegate':fx('authority.response',delegate),
 'cross-company':fx('authority.response',changed(delegate,'actor.companyId',other),'reject','invariant'),
 'wrong-destination':fx('authority.response',changed(delegate,'destination.companyId',other),'reject','invariant'),
 'wrong-agent':fx('authority.response',changed(delegate,'actor.agentPrincipal',third),'reject','invariant'),
 'record':fx('shared.record',record),'record-cross-company':fx('shared.record',changed(record,'actor.companyId',other),'reject','invariant'),
 'record-cross-destination':fx('shared.record',changed(record,'destination.companyId',other),'reject','invariant'),
 'pair-erases-shared':fx('shared.record',{...record,pairErase:'include'},'reject','const'),
 'hidden-private-transcript':fx('shared.record',{...record,privateTranscript:'must never be copied'},'reject','unknown_field'),
 'receipt-query':fx('receipt.request',{schemaVersion:1,context:nativeContext,authorityId:third,operationId:other}),
 'receipt-found':fx('receipt.response',{code:'found',operationId:other,record}),
 'receipt-absent':fx('receipt.response',{code:'absent',operationId:other,absence:'authoritatively_proven'}),
 'receipt-wrong-operation':fx('receipt.response',{code:'found',operationId:third,record},'reject','invariant'),
 },rules:[...commonRules('authority.response'),rule('authorize-company','authority.request','same','context.companyId','destination.companyId'),rule('record-company','shared.record','same','companyId','actor.companyId'),rule('record-destination','shared.record','same','companyId','destination.companyId'),rule('receipt-operation','receipt.response','same','operationId','record.operationId',{when:{path:'code',equals:'found'}})],metadata:{routes:['POST /api/matrix/v1/cloud/controller/company-agent/authority','POST /api/matrix/v1/cloud/controller/company-agent/operations/result'],migration_proposal:'0425_company_agent_authority.sql'}
}];
// Reuse the complete frozen human command union, rather than inventing a reduced board language.
const board=JSON.parse(readFileSync(resolve(root,'spec/company-board/v1.1/contract.json')));
function renameRefs(value,prefix){if(Array.isArray(value))return value.map(x=>renameRefs(x,prefix));if(value&&typeof value==='object')return Object.fromEntries(Object.entries(value).map(([k,v])=>[k,k==='ref'?prefix+v:renameRefs(v,prefix)]));return value;}
for(const [name,schema]of Object.entries(board.types))types[`board_${name}`]=renameRefs(schema,'board_');
types.board_agent_command=o({schemaVersion:c(1),kind:c('service_actor'),context:r('bridge_context'),authorityId:r('uuid'),operationId:r('uuid'),command:r('board_command')});
types.board_agent_result=u(o({code:c('ok'),operationId:r('uuid'),cardId:r('uuid'),cardRevision:r('generation'),boardRevision:r('generation'),record:r('shared_record')}),r('bridge_result'));
const boardFixtures={};
for(const entry of board.fixtures){if(entry.expect!=='accept')continue;const body=JSON.parse(readFileSync(resolve(root,'spec/company-board/v1.1',entry.file)));if(['create','patch','checklist','attachment','accept','archive','undo'].includes(body.operation))boardFixtures[`borrow-${entry.file.slice(9,-5)}`]=fx('agent-command.request',{...baseRequest,kind:'service_actor',operationId:body.requestId,command:body});}
const command={schemaVersion:1,requestId:other,operation:'patch',cardId:third,expectedCardRevision:3,patch:{status:'done'}};
for(const [op,fields] of Object.entries({create:{title:'Công việc'},accept:{expectedCardRevision:3,status:'in_progress'},archive:{expectedCardRevision:3,archived:true}}))boardFixtures[op]=fx('agent-command.request',{...baseRequest,kind:'service_actor',command:{schemaVersion:1,requestId:other,operation:op,cardId:third,...fields}});
boardFixtures.done=fx('agent-command.request',{...baseRequest,kind:'service_actor',command});
boardFixtures['forged-actor']=fx('agent-command.request',{...baseRequest,kind:'service_actor',command,actor:delegate.actor},'reject','unknown_field');
boardFixtures['wrong-operation-id']=fx('agent-command.request',{...baseRequest,kind:'service_actor',command:{...command,requestId:id}},'reject','invariant');
boardFixtures.applied=fx('agent-command.response',{code:'ok',operationId:other,cardId:third,cardRevision:4,boardRevision:8,record});
boardFixtures['wrong-card-revision']=fx('agent-command.response',{code:'ok',operationId:other,cardId:third,cardRevision:5,boardRevision:8,record},'reject','invariant');
packs.push({name:'company-board',version:'1.2',base:'v1.1',exports:{'agent-command.request':'CompanyBoardAgentCommand','agent-command.response':'CompanyBoardAgentResult'},messages:{'agent-command.request':'board_agent_command','agent-command.response':'board_agent_result'},fixtures:boardFixtures,rules:[rule('board-operation','agent-command.request','same','operationId','command.requestId'),rule('board-record-operation','agent-command.response','same','operationId','record.operationId',{when:{path:'code',equals:'ok'}}),rule('board-record-revision','agent-command.response','same','cardRevision','record.revision',{when:{path:'code',equals:'ok'}}),rule('board-record-id','agent-command.response','same','cardId','record.objectId',{when:{path:'code',equals:'ok'}})],metadata:{routes:['POST /api/matrix/v1/cloud/controller/company-board/commands'],migration_proposal:'0426_company_board_agent_commands.sql'}});
Object.assign(types,{
 chats_query:u(
  o({operation:c('sources'),cursor:u(s(),n)}),
  o({operation:c('history'),channelId:r('uuid'),threadRootEventId:u(r('event_id'),n),cursor:u(s(),n),limit:{type:'integer',min:1,max:100}}),
  o({operation:c('search'),channelIds:{...a(r('uuid'),100,1),unique:true},query:s(200),cursor:u(s(),n),limit:{type:'integer',min:1,max:100}}),
  o({operation:c('send'),channelId:r('uuid'),threadRootEventId:u(r('event_id'),n),body:s(24000)})
 ),
 chats_request:o({...types.domain_context.required,schemaVersion:c(1),query:r('chats_query')}),
 chat_source:o({channelId:r('uuid'),roomId:r('room_id'),name:s(80),audienceGeneration:r('generation'),canRead:b,canWrite:b}),
 chat_message:o({channelId:r('uuid'),roomId:r('room_id'),eventId:r('event_id'),threadRootEventId:r('event_id'),senderLabel:s(160),body:s(24000),sourceGeneration:r('generation')}),
 chats_result:u(
  o({code:c('ok'),state:c('sources'),sources:a(r('chat_source')),nextCursor:u(s(),n)}),
  o({code:c('ok'),state:e('page','partial'),messages:a(r('chat_message')),nextCursor:u(s(),n)}),
  o({code:c('ok'),state:c('sent'),operationId:r('uuid'),eventId:r('event_id'),record:r('shared_record')}),r('bridge_result')
 ),
 batch_request:o({schemaVersion:c(1),executorId:r('uuid'),batchId:r('uuid'),roomId:r('room_id'),threadRootEventId:r('event_id'),fromToken:s(4096),throughToken:s(4096),triggerEventIds:{...a(r('event_id'),500,1),unique:true},sealedPageRef:s(),sealedPageSha256:r('digest')}),
 batch_result:o({schemaVersion:c(1),state:e('queued','duplicate'),batchId:r('uuid'),taskId:r('uuid'),threadRootEventId:r('event_id'),triggerEventIds:{...a(r('event_id'),500,1),unique:true},acknowledgedThroughToken:s(4096),pendingTurns:c(1)}),
 intake_disposition:u(
  o({schemaVersion:c(1),state:c('retry'),classification:e('transient_503','rate_limited','rotation','network'),checkpoint:c('retain'),poisonAttemptIncrement:c(0)}),
  o({schemaVersion:c(1),state:c('poison_terminal'),classification:c('deterministically_unprocessable'),attempts:{type:'integer',min:1,max:5},ageMs:r('counter'),taskId:r('uuid'),threadRootEventId:r('event_id'),notice:o({state:e('published','authority_prevented'),operationId:r('uuid')}),disposition:c('body_free')})
 ),
});
packs.push({name:'company-channels',version:'1.1',base:'v1',exports:{'agent-chats.request':'CompanyAgentChatsRequest','agent-chats.response':'CompanyAgentChatsResult'},messages:{'agent-chats.request':'chats_request','agent-chats.response':'chats_result'},fixtures:{
 'search':fx('agent-chats.request',{...baseRequest,query:{operation:'search',channelIds:[other,third],query:'quyết định',cursor:null,limit:100}}),
 'search-duplicate-source':fx('agent-chats.request',{...baseRequest,query:{operation:'search',channelIds:[other,other],query:'test',cursor:null,limit:100}},'reject','variant'),
 'send':fx('agent-chats.request',{...baseRequest,query:{operation:'send',channelId:other,threadRootEventId:'$thread',body:'Đã hoàn thành'}}),
 'sources':fx('agent-chats.response',{code:'ok',state:'sources',sources:[{channelId:other,roomId:dest.roomId,name:'Kế hoạch',audienceGeneration:3,canRead:true,canWrite:true}],nextCursor:null}),
 'page':fx('agent-chats.response',{code:'ok',state:'page',messages:[{channelId:other,roomId:dest.roomId,eventId:'$message',threadRootEventId:'$thread',senderLabel:'An',body:'Nguồn công ty',sourceGeneration:4}],nextCursor:'opaque-next=='}),
 'empty':fx('agent-chats.response',{code:'ok',state:'page',messages:[],nextCursor:null}),
 'denied':fx('agent-chats.response',{code:'authority_denied',requestId:id,retry:'reauthorize'}),
 'sent':fx('agent-chats.response',{code:'ok',state:'sent',operationId:other,eventId:'$sent',record:{...record,domain:'chats',objectId:'$sent'}}),
 },rules:[rule('sent-operation','agent-chats.response','same','operationId','record.operationId',{when:{path:'state',equals:'sent'}}),rule('sent-event','agent-chats.response','same','eventId','record.objectId',{when:{path:'state',equals:'sent'}})],metadata:{routes:['POST /api/matrix/v1/cloud/controller/company-agent/chats'],migration_proposal:'0427_company_agent_channels_intake.sql'}});
const batch={schemaVersion:1,executorId:third,batchId:id,roomId:dest.roomId,threadRootEventId:'$thread',fromToken:'s0_1=opaque',throughToken:'s0_900=opaque',triggerEventIds:['$trigger1','$trigger2'],sealedPageRef:'intake/encrypted/page',sealedPageSha256:digest};
packs.push({name:'company-ai',version:'2.1',base:'v2',exports:{'intake-batch.request':'CompanyAIIntakeBatchRequest','intake-batch.response':'CompanyAIIntakeBatchResult','intake-disposition':'CompanyAIIntakeDisposition'},messages:{'intake-batch.request':'batch_request','intake-batch.response':'batch_result','intake-disposition':'intake_disposition'},fixtures:{
 'catch-up':fx('intake-batch.request',batch),
 'duplicate-trigger':fx('intake-batch.request',{...batch,triggerEventIds:['$trigger1','$trigger1']},'reject','unique'),
 'one-turn':fx('intake-batch.response',{schemaVersion:1,state:'queued',batchId:id,taskId:other,threadRootEventId:'$thread',triggerEventIds:batch.triggerEventIds,acknowledgedThroughToken:batch.throughToken,pendingTurns:1}),
 'multiple-pending':fx('intake-batch.response',{schemaVersion:1,state:'queued',batchId:id,taskId:other,threadRootEventId:'$thread',triggerEventIds:batch.triggerEventIds,acknowledgedThroughToken:batch.throughToken,pendingTurns:2},'reject','const'),
 'transient':fx('intake-disposition',{schemaVersion:1,state:'retry',classification:'transient_503',checkpoint:'retain',poisonAttemptIncrement:0}),
 'poison':fx('intake-disposition',{schemaVersion:1,state:'poison_terminal',classification:'deterministically_unprocessable',attempts:5,ageMs:2000,taskId:id,threadRootEventId:'$thread',notice:{state:'published',operationId:other},disposition:'body_free'}),
 'lost-authority':fx('intake-disposition',{schemaVersion:1,state:'poison_terminal',classification:'deterministically_unprocessable',attempts:3,ageMs:900000,taskId:id,threadRootEventId:'$thread',notice:{state:'authority_prevented',operationId:other},disposition:'body_free'}),
 'transient-not-poison':fx('intake-disposition',{schemaVersion:1,state:'poison_terminal',classification:'transient_503',attempts:5,ageMs:2000,taskId:id,threadRootEventId:'$thread',notice:{state:'published',operationId:other},disposition:'body_free'},'reject','variant'),
 },rules:[],metadata:{routes:['POST /api/matrix/v1/cloud/controller/company-ai/intake-batch'],migration_proposal:'0427_company_agent_channels_intake.sql'}});
const files=JSON.parse(readFileSync(resolve(root,'spec/company-drive-files/v1.2/contract.json')));
for(const [name,schema]of Object.entries(files.types))types[`files_${name}`]=renameRefs(schema,'files_');
Object.assign(types,{
 files_command:u(
  o({operation:c('reserve'),name:r('files_name'),contentType:r('files_content_type'),size:r('files_size'),sha256:r('digest')}),
  o({operation:c('publish'),file:r('files_file_ref'),uploadSessionId:r('uuid')}),
  o({operation:c('status'),file:r('files_file_ref')}),
  o({operation:c('download_grant'),file:r('files_file_ref')})
 ),
 files_request:o({...baseSchema(),command:r('files_command')}),
 files_result:u(
  o({code:c('ok'),state:c('reserved'),operationId:r('uuid'),file:r('files_file_ref'),uploadSessionId:r('uuid')}),
  o({code:c('ok'),state:e('ready','uploading','failed'),operationId:r('uuid'),file:r('files_file_ref')}),
  o({code:c('ok'),state:c('published'),operationId:r('uuid'),file:r('files_file_ref'),record:r('shared_record')}),
  o({code:c('ok'),state:c('bytes_grant'),operationId:r('uuid'),file:r('files_file_ref'),grantId:r('uuid'),expiresAtMs:r('generation'),integrity:c('verify_size_sha256_before_materialize')}),r('bridge_result')
 ),
 brain_source:u(o({kind:c('message'),channelId:r('uuid'),eventId:r('event_id'),sourceGeneration:r('generation')}),o({kind:c('file'),file:r('files_file_ref')}),o({kind:c('member_instruction'),taskId:r('uuid')})),
 brain_command:u(
  o({operation:c('read'),projectId:u(r('uuid'),n),query:s(200),cursor:u(s(),n)}),
  o({operation:c('write'),factId:r('uuid'),kind:e('fact','decision','open_question'),text:s(4000),sources:a(r('brain_source'),20,1)}),
  o({operation:c('correct'),factId:r('uuid'),expectedRevision:r('generation'),text:s(4000),sources:a(r('brain_source'),20,1)})
 ),
 brain_request:o({...baseSchema(),command:r('brain_command')}),
 brain_fact:o({factId:r('uuid'),revision:r('generation'),kind:e('fact','decision','open_question'),text:s(4000),sources:a(r('brain_source'),20,1),record:r('shared_record')}),
 brain_result:u(o({code:c('ok'),state:e('page','partial'),facts:a(r('brain_fact')),nextCursor:u(s(),n)}),o({code:c('ok'),state:c('applied'),operationId:r('uuid'),fact:r('brain_fact')}),r('bridge_result')),
 directory_request:o({...baseSchema(),query:s(120,0),cursor:u(s(),n),limit:{type:'integer',min:1,max:100}}),
 directory_person:o({kind:e('member','service_agent'),memberRef:{type:'string',min:43,max:43,pattern:'[A-Za-z0-9_-]{43}'},displayName:s(160),role:e('owner','admin','member','service'),title:u(s(160),n)}),
 directory_result:u(o({code:c('ok'),state:e('page','partial'),people:a(r('directory_person')),nextCursor:u(s(),n),authorityGeneration:r('generation')}),r('bridge_result')),
});
function baseSchema(){return {schemaVersion:c(1),...types.domain_context.required};}
const file={v:2,company_id:id,audience:{kind:'channel',channel_id:other,visibility:'private'},file_id:third,revision:1,name:'Bản kế hoạch.pdf',content_type:'application/pdf',size:512,sha256:digest};
const fileRecord={...record,domain:'files',objectId:third,revision:1};
packs.push({name:'company-drive-files',version:'1.3',base:'v1.2',exports:{'agent-files.request':'CompanyAgentFilesRequest','agent-files.response':'CompanyAgentFilesResult'},messages:{'agent-files.request':'files_request','agent-files.response':'files_result'},fixtures:{
 'reserve':fx('agent-files.request',{...baseRequest,command:{operation:'reserve',name:file.name,contentType:file.content_type,size:file.size,sha256:digest}}),
 'publish':fx('agent-files.request',{...baseRequest,command:{operation:'publish',file,uploadSessionId:id}}),
 'read':fx('agent-files.request',{...baseRequest,command:{operation:'download_grant',file}}),
 'bytes':fx('agent-files.response',{code:'ok',state:'bytes_grant',operationId:other,file,grantId:id,expiresAtMs:9000000,integrity:'verify_size_sha256_before_materialize'}),
 'published':fx('agent-files.response',{code:'ok',state:'published',operationId:other,file,record:fileRecord}),
 'wrong-file-company':fx('agent-files.response',{code:'ok',state:'published',operationId:other,file:{...file,company_id:other},record:fileRecord},'reject','invariant'),
 'raw-provider-url':fx('agent-files.response',{code:'ok',state:'bytes_grant',operationId:other,file,grantId:id,expiresAtMs:9000000,integrity:'verify_size_sha256_before_materialize',url:'https://private-provider.test/token'},'reject','variant'),
 },rules:[rule('file-company','agent-files.response','same','file.company_id','record.companyId',{when:{path:'state',equals:'published'}}),rule('file-id','agent-files.response','same','file.file_id','record.objectId',{when:{path:'state',equals:'published'}}),rule('file-revision','agent-files.response','same','file.revision','record.revision',{when:{path:'state',equals:'published'}}),rule('file-hash','agent-files.response','same','file.sha256','record.contentSha256',{when:{path:'state',equals:'published'}})],metadata:{routes:['POST /api/matrix/v1/cloud/controller/company-agent/files'],migration_proposal:'0428_company_agent_knowledge_files.sql'}});
const fact={factId:third,revision:4,kind:'fact',text:'Cuộc họp lúc 09:00',sources:[{kind:'member_instruction',taskId:id}],record:{...record,domain:'brain',contentSha256:createHash('sha256').update('Cuộc họp lúc 09:00').digest('hex')}};
packs.push({name:'company-project-brain',version:'4.2',base:'v4.1',exports:{'agent-brain.request':'CompanyAgentBrainRequest','agent-brain.response':'CompanyAgentBrainResult'},messages:{'agent-brain.request':'brain_request','agent-brain.response':'brain_result'},fixtures:{
 'remember':fx('agent-brain.request',{...baseRequest,command:{operation:'write',factId:third,kind:'fact',text:fact.text,sources:fact.sources}}),
 'correct':fx('agent-brain.request',{...baseRequest,command:{operation:'correct',factId:third,expectedRevision:3,text:fact.text,sources:fact.sources}}),
 'missing-source':fx('agent-brain.request',{...baseRequest,command:{operation:'write',factId:third,kind:'fact',text:fact.text,sources:[]}},'reject','variant'),
 'applied':fx('agent-brain.response',{code:'ok',state:'applied',operationId:other,fact}),
 'wrong-fact-id':fx('agent-brain.response',{code:'ok',state:'applied',operationId:other,fact:{...fact,factId:other}},'reject','invariant'),
 'recall':fx('agent-brain.response',{code:'ok',state:'page',facts:[fact],nextCursor:null}),
 'empty':fx('agent-brain.response',{code:'ok',state:'page',facts:[],nextCursor:null}),
 },rules:[rule('brain-record-id','agent-brain.response','same','fact.factId','fact.record.objectId',{when:{path:'state',equals:'applied'}}),rule('brain-record-revision','agent-brain.response','same','fact.revision','fact.record.revision',{when:{path:'state',equals:'applied'}}),rule('brain-record-operation','agent-brain.response','same','operationId','fact.record.operationId',{when:{path:'state',equals:'applied'}})],metadata:{routes:['POST /api/matrix/v1/cloud/controller/company-agent/brain'],migration_proposal:'0428_company_agent_knowledge_files.sql'}});
packs.push({name:'company-directory',version:1,exports:{'agent-directory.request':'CompanyAgentDirectoryRequest','agent-directory.response':'CompanyAgentDirectoryResult'},messages:{'agent-directory.request':'directory_request','agent-directory.response':'directory_result'},fixtures:{
 'list':fx('agent-directory.request',{...baseRequest,query:'',cursor:null,limit:100}),
 'search':fx('agent-directory.request',{...baseRequest,query:'An',cursor:'opaque==',limit:10}),
 'people':fx('agent-directory.response',{code:'ok',state:'page',people:[{kind:'member',memberRef:'m'.repeat(43),displayName:'An',role:'member',title:'Thiết kế'}],nextCursor:null,authorityGeneration:3}),
 'empty':fx('agent-directory.response',{code:'ok',state:'page',people:[],nextCursor:null,authorityGeneration:3}),
 'denied':fx('agent-directory.response',{code:'authority_denied',requestId:id,retry:'reauthorize'}),
 'personal-email':fx('agent-directory.response',{code:'ok',state:'page',people:[{kind:'member',memberRef:'m'.repeat(43),displayName:'An',role:'member',title:null,email:'private@test.invalid'}],nextCursor:null,authorityGeneration:3},'reject','variant'),
 },rules:[],metadata:{routes:['POST /api/matrix/v1/cloud/controller/company-agent/directory'],migration_proposal:'0428_company_agent_knowledge_files.sql'}});
// Poison threshold is attempts >=5 OR age >=15m; transient errors never enter it.
const poison=types.intake_disposition.anyOf[1];
const agePoison=clone(poison);agePoison.required.attempts.max=4;agePoison.required.ageMs={type:'integer',min:900000,max:9007199254740991};
poison.required.attempts=c(5);types.intake_disposition.anyOf.push(agePoison);
const intake=packs.find(p=>p.name==='company-ai');
intake.fixtures['premature-poison']=fx('intake-disposition',{schemaVersion:1,state:'poison_terminal',classification:'deterministically_unprocessable',attempts:2,ageMs:1000,taskId:id,threadRootEventId:'$thread',notice:{state:'published',operationId:other},disposition:'body_free'},'reject','variant');

packs[0].fixtures['receipt-cross-company']=fx('receipt.response',{code:'found',operationId:other,record:changed(record,'actor.companyId',other)},'reject','invariant');
boardFixtures['wrong-record-domain']=fx('agent-command.response',{code:'ok',operationId:other,cardId:third,cardRevision:4,boardRevision:8,record:{...record,domain:'files'}},'reject','variant');
// Domain provenance never accepts a shared record for an unrelated domain.
for(const [typeName,domain]of [['board_agent_result','board'],['chats_result','chats'],['files_result','files'],['brain_fact','brain']]){
 const recordType=`${domain}_shared_record`;
 types[recordType]=o({...types.shared_record.required,domain:c(domain)});
 const replace=x=>{if(!x||typeof x!=='object')return;if(x.ref==='shared_record')x.ref=recordType;for(const v of Object.values(x))replace(v);};
 replace(types[typeName]);
}
// Types must be declared before their users in generated TS, including reused schemas.
function orderTypes(source){const result={},visited=new Set();function visit(name){if(visited.has(name))return;visited.add(name);const walk=x=>{if(!x||typeof x!=='object')return;if(x.ref)visit(x.ref);for(const [key,v]of Object.entries(x))if(key!=='ref')walk(v);};walk(source[name]);result[name]=source[name];}for(const key of Object.keys(source))visit(key);return result;}
const transientRetry=types.intake_disposition.anyOf[0];
types.intake_disposition.anyOf.push(o({schemaVersion:c(1),state:c('retry'),classification:c('deterministically_unprocessable'),checkpoint:c('retain'),poisonAttemptIncrement:c(1),attempts:{type:'integer',min:1,max:4},ageMs:{type:'integer',min:0,max:899999},taskId:r('uuid'),threadRootEventId:r('event_id')}));
intake.fixtures['poison-retry']=fx('intake-disposition',{schemaVersion:1,state:'retry',classification:'deterministically_unprocessable',checkpoint:'retain',poisonAttemptIncrement:1,attempts:2,ageMs:1000,taskId:id,threadRootEventId:'$thread'});
types.batch_exchange=o({request:r('batch_request'),response:r('batch_result')});
intake.messages['intake-batch.exchange']='batch_exchange';intake.exports['intake-batch.exchange']='CompanyAIIntakeBatchExchange';
const exchange={request:batch,response:intake.fixtures['one-turn'].value};
intake.fixtures['batch-exchange']=fx('intake-batch.exchange',exchange);
for(const [key,replacement]of [['batchId',third],['threadRootEventId','$wrong'],['triggerEventIds',['$trigger1']],['acknowledgedThroughToken','not-the-acknowledged-range']])intake.fixtures[`exchange-${key}`]=fx('intake-batch.exchange',changed(exchange,`response.${key}`,replacement),'reject','invariant');
for(const [req,res]of [['batchId','batchId'],['threadRootEventId','threadRootEventId'],['triggerEventIds','triggerEventIds'],['throughToken','acknowledgedThroughToken']])intake.rules.push(rule(`batch-retains-${req}`,'intake-batch.exchange','same',`request.${req}`,`response.${res}`));
intake.metadata.conformance_only_messages=['intake-batch.exchange'];
for(const p of packs){
 p.directions={controller_to_platform:{from:'authenticated controller host',to:'platform current authority',forbidden_fields:['ownerUserId','personalWallet','renewableSegments','actor','memberPrincipal','membershipIncarnation','accessToken','modelToken']},platform_to_controller:{from:'platform current authority',to:'bound controller',forbidden_fields:['ownerUserId','personalWallet','renewableSegments','accessToken','modelToken']},conformance:{from:'conformance vector',to:'conformance validators',forbidden_fields:[]}};
 p.messageDirections=Object.fromEntries(Object.keys(p.messages).map(name=>[name,name.endsWith('.request')?'controller_to_platform':name.endsWith('.exchange')?'conformance':'platform_to_controller']));
 for(const [message,prefix,condition]of p.name==='company-agent'?[['receipt.response','record',{path:'code',equals:'found'}]]:p.name==='company-board'?[['agent-command.response','record',{path:'code',equals:'ok'}]]:p.name==='company-channels'?[['agent-chats.response','record',{path:'state',equals:'sent'}]]:p.name==='company-drive-files'?[['agent-files.response','record',{path:'state',equals:'published'}]]:p.name==='company-project-brain'?[['agent-brain.response','fact.record',{path:'state',equals:'applied'}]]:[]){
  for(const right of ['actor.companyId','destination.companyId'])p.rules.push(rule(`${prefix}-same-${right}`,message,'same',`${prefix}.companyId`,`${prefix}.${right}`,{when:condition}));
 }
}

// Give every rejected relation a concrete counterexample where it is meaningful.
for(const p of packs){
 for(const [key,value]of Object.entries(p.fixtures)){
  if(value.expect!=='accept')continue;
  const raw=value.value;
  if(raw.code==='ok'&&['sent','published','applied'].includes(raw.state)){
   const recordPath=raw.state==='applied'?'fact.record':'record';
   for(const ruleDef of p.rules??[]){
    if(ruleDef.op!=='same'||Array.isArray(ruleDef.right)||!ruleDef.right.startsWith(recordPath))continue;
    const replacement=ruleDef.right.endsWith('revision')?9:ruleDef.right.endsWith('contentSha256')?'b'.repeat(64):third;
    const broken=changed(raw,ruleDef.right,replacement);
    if(JSON.stringify(broken)!==JSON.stringify(raw))p.fixtures[`${key}-invalid-${ruleDef.id}`]=fx(value.message,broken,'reject','invariant');
   }
  }
 }
}
let ts='// Generated by spec/company-agent/author-domains.mjs.\nimport { z } from "zod";\nimport { CompanyBoardCommandV11Schema } from "./company-board.js";\n'+helper;
for(const [index,p]of packs.entries()){
 p.selection={profile:`atum.${p.name}/${p.version}`,header:p.name==='company-project-brain'?'X-Atum-Company-Project-Brain':'Atum-Company-Wire',value:String(p.version),unsupported:'update_required; never select by rank or fall back to personal authority'};
 const readme=readFileSync(resolve(root,`spec/company-agent/readme-domains-${p.name}.md`),'utf8');
 const contract=makePack(p,readme);const prefix=`D${index}_`;
 for(const [name,schema]of Object.entries(orderTypes(contract.types)))ts+=`const ${prefix}${name}Schema = ${name==='board_command'?'CompanyBoardCommandV11Schema':compile(schema,prefix)};\n`;
 for(const [name,type]of Object.entries(p.messages))ts+=`export const ${p.exports[name]}Schema = ${prefix}${type}Schema${refine(p.rules.filter(x=>x.message===name))};\nexport type ${p.exports[name]} = z.infer<typeof ${p.exports[name]}Schema>;\n`;
 ts+=`export const ${p.name.replaceAll('-','_').toUpperCase()}_DOMAIN_PROFILE = "atum.${p.name}/${p.version}" as const;\n`;
}
const target=resolve(root,'packages/protocol/src/company-agent-domains.ts');
if(check){if(readFileSync(target,'utf8')!==ts)throw Error('domain runtime schema drift');}else writeFileSync(target,ts);
console.log(`COS_DOMAIN_PACKS_OK packs=${packs.length}`);
