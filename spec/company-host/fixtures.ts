import {readFileSync} from 'node:fs';
const fixture=(path:string)=>JSON.parse(readFileSync(new URL(`../${path}`,import.meta.url),'utf8'));
const brain=(name:string)=>fixture(`company-project-brain/v4/fixtures/${name}.json`);
const board=(name:string)=>fixture(`company-board/v1.1/fixtures/${name}.json`);
export const companyId='77000000-0000-4000-8000-000000000001';
export const otherId='77000000-0000-4000-8000-000000000002';
export const hostBinding={owner:companyId,agent:otherId,companyId,computer:'77000000-0000-4000-8000-000000000003',
  incarnation:'77000000-0000-4000-8000-000000000004',generation:1,memberPrincipal:'77000000-0000-4000-8000-000000000005',
  membershipIncarnation:null,membershipEpoch:1,authorityGeneration:1,bindingRevision:1,
  audience:{kind:'company',id:companyId},payer:companyId,budgetScope:companyId};
const withoutLease=(value:Record<string,unknown>)=>{
  const {holderId:_holder,leaseToken:_lease,...rest}=value;return rest;
};
export const hostCalls=[
  {operation:'company.read',payload:{}},
  ...['channels.list','members.list'].map(operation=>({operation,payload:{cursor:null,limit:100}})),
  {operation:'channel.members',payload:{cursor:null,limit:100,channelId:otherId}},
  {operation:'board.list',payload:board('list.request')},
  {operation:'board.revision',payload:{}},
  {operation:'board.card',payload:{cardId:otherId}},
  {operation:'board.search',payload:board('search.request')},
  {operation:'board.activity',payload:board('activity.request')},
  {operation:'board.evidence',payload:board('evidence.request')},
  {operation:'project.work',payload:{cursor:null}},
  {operation:'project.snapshot',payload:fixture('company-project-brain/v4.1/fixtures/snapshot.request.json')},
  {operation:'project.checkpoint',payload:fixture('company-project-brain/v4.1/fixtures/checkpoint.request.json')},
  {operation:'project.receipt',payload:withoutLease(brain('receipt-channel.request'))},
  {operation:'project.summary',payload:withoutLease(brain('summary-commit.request'))},
  ...['files.status','files.download','files.preview'].map(operation=>({operation,payload:{
    file:{...fixture('company-project-brain/v4.1/fixtures/file-grant.request.json').file,company_id:companyId},audienceGeneration:1,viewerAdmissionEpoch:1,
    ...(operation!=='files.status'?{requestId:otherId}:{}),...(operation==='files.preview'?{transformVersion:1}:{})}})),
  {operation:'reminders.work',payload:{cursor:null}},
  {operation:'reminders.commit',payload:{schemaVersion:1,occurrenceId:otherId,cardId:otherId,cardRevision:1,
    reminderKind:'due',claimGeneration:1,claimHolderId:otherId,claimToken:'a'.repeat(64),outcome:'suppressed',publishedEvent:null}},
  {operation:'welcome.work',payload:{cursor:null}},
  {operation:'welcome.commit',payload:{schemaVersion:1,intentId:otherId,transactionId:'atum-company-welcome-'+'a'.repeat(32),roomId:'!room:invalid',eventId:'$welcome'}},
];
export function hostRequest(call:unknown,binding=hostBinding) {
  const op=(call as {operation:string}).operation;
  const purpose=op.startsWith('reminders.')?'company-reminders':op.startsWith('welcome.')?'company-welcome':'company-project-refresh';
  return {profile:'atum.company-host/1',binding:structuredClone(binding),processCredentialId:'b'.repeat(64),operationId:'native-operation',effectId:'native-effect',
    source:{kind:'schedule',job:purpose==='company-reminders'?'000000000003':purpose==='company-welcome'?'000000000004':'000000000002',purpose,scheduledAt:1794528000000},call};
}
