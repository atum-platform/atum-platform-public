import assert from 'node:assert/strict';
import {test} from 'node:test';

import {credentialDigest} from './cloud-execution-authority.ts';
import {matrixCompanyChannelRoomController} from './matrix-company-channel-room-controller.ts';
import {MatrixAuthorityError,type MasAuthority} from './matrix-authority.ts';

const issuer='https://team-room.test/';
const controller='73000000-0000-4000-8000-000000000001';
const executor='73000000-0000-4000-8000-000000000002';
const managerPrincipal='73000000-0000-4000-8000-000000000003';
const company='73000000-0000-4000-8000-000000000004';
const channel='73000000-0000-4000-8000-000000000005';
const unavailableChannel='73000000-0000-4000-8000-000000000011';
const conversation='73000000-0000-4000-8000-000000000012';
const attempt='73000000-0000-4000-8000-000000000006';
const holder='73000000-0000-4000-8000-000000000007';
const operationId='73000000-0000-4000-8000-000000000008';
const memberPrincipal='73000000-0000-4000-8000-000000000009';
const removedPrincipal='73000000-0000-4000-8000-000000000010';
const managerUserId='@manager:team-room.test';
const memberUserId='@member:team-room.test';
const removedUserId='@removed:team-room.test';
const roomId='!general:team-room.test';
const leaseToken='l'.repeat(64);
const bearer='c'.repeat(43);
const sessionId='TEAMROOMSESSION';
const memberRef='A'.repeat(43);
const removedRef='B'.repeat(43);
const policyWitness='d'.repeat(64);
const target={kind:'channel' as const,channelId:channel};
const conversationTarget={kind:'conversation' as const,conversationId:conversation,conversationKind:'dm' as const,
  participantSetDigest:'e'.repeat(64)};
const conversationRoomId='!dm:team-room.test';
const conversationRoomDigest='f'.repeat(64);

function assignment(overrides:Record<string,unknown>={}) {
  return {schemaVersion:1,manager:{schemaVersion:1,executorId:executor,managerPrincipal,managerUserId,
    deviceId:'ATUM_TEAM_MANAGER_DEVICE',assignmentEpoch:1,storeGeneration:1,custodyGeneration:1,
    sessionState:'active',trustState:'active',role:'shared_sdk_channel_room_manager',
    capabilityProfile:'team_space_channel_rooms_only',...overrides},_issuer:issuer,_masUser:'TEAMMANAGER',_sessionId:sessionId};
}
function plan(overrides:Record<string,unknown>={}) {
  return {schemaVersion:1,companyId:company,channelId:channel,companyGeneration:4,channelGeneration:2,
    channelState:'active',posting:'open',displayName:'General 团队',issuer,managerPrincipal,
    managerMasUser:'TEAMMANAGER',managerUserId,assignmentEpoch:1,
    members:[{principal:memberPrincipal,masUser:'MEMBER',userId:memberUserId}],
    exclusions:[{principal:removedPrincipal,masUser:'REMOVED',userId:removedUserId}],attemptId:attempt,
    createState:'bound',roomState:'reconciling',roomId,reconciledAuthorityGeneration:3,
    reconciledChannelGeneration:2,reconciledManagerAssignmentEpoch:1,reconciledChannelState:'active',...overrides};
}
function exactRoomPlan(schema:2|3|4|5|6) {
  return {schemaVersion:schema,companyId:company,...(schema===2?{channelId:channel,channelGeneration:2}:{target,targetGeneration:2}),
    companyGeneration:4,planGeneration:2,desiredRecipients:[{memberRef,admissionEpoch:1,admissionGeneration:1,
      principal:memberPrincipal,userId:memberUserId}],exclusions:[{memberRef:removedRef,admissionEpoch:1,
      reason:'removed',principal:removedPrincipal,userId:removedUserId}],unresolvedAdmissions:[],possibleGrants:[{
      memberRef:removedRef,admissionEpoch:1,principal:removedPrincipal,userId:removedUserId,source:'acknowledged'}],
    action:'reconcile',metadata:{displayName:'General 团队',topic:'Updates',posting:'enabled',metadataRevision:2,
      ...(schema>=4?{avatarUri:'mxc://matrix.atum.app/company-logo',avatarRevision:3}:{})},
    ...(schema>=5?{roomMentionUserIds:[memberUserId]}:{}),
    ...(schema===6?{announcement:true,postingUserIds:[memberUserId]}:{})};
}
function exactReconciled(schema:2|3|4|5|6) {
  return {schemaVersion:schema,companyId:company,...(schema===2?{channelId:channel}:{target}),planGeneration:2,
    state:'complete',remainingUnresolved:0};
}
function conversationLifecycle(overrides:Record<string,unknown>={}) {
  return {schemaVersion:2,companyId:company,target:conversationTarget,attemptId:attempt,state:'new',
    companyGeneration:4,targetGeneration:2,assignmentEpoch:1,managerUserId,roomId:null,roomDigest:null,...overrides};
}
function request(path:string,body?:Record<string,unknown>,query='',headers:Record<string,string>={}) {
  return new Request(`https://api.test/company-channel-rooms/${path}${query}`,{method:body?'POST':'GET',headers:{
    authorization:`Bearer ${bearer}`,'x-atum-controller':controller,...body?{'content-type':'application/json'}:{},...headers,
  },...body?{body:JSON.stringify(body)}:{}});
}
function fixture(options:{
  enabled?:boolean; conversations?:boolean; privateAssignment?:Record<string,unknown>; privatePlan?:Record<string,unknown>;
  work?:unknown; conversationWork?:unknown; conversationLifecycleResult?:unknown;
  recoveryResult?:unknown;
  statusSequence?:Array<'active'|'locked'|'deactivated'>; matrixId?:Record<string,string>;
  provider?:'ok'|'throw'|'503'|'malformed'|'bad-token'|'short-token'|'bad-session'; commit?:unknown; commitThrows?:boolean;
  staleBegin?:boolean; retain?:'throw'|'fresh'; unavailableChannel?:string; assignmentAfterRotate?:Record<string,unknown>;
  roomError?:{name:string;reason:'stale_plan'|'witness_incomplete'|'plan_too_large'|'participant_digest_mismatch'};
}={}) {
  const calls:Array<{name:string;args:Record<string,unknown>}>=[];
  const sessions:string[]=[];let statusIndex=0;let begins=0;
  const binding=options.privateAssignment??assignment();const currentPlan=options.privatePlan??plan();
  const mas:MasAuthority={introspect:async()=>null,agentUser:async()=>({id:'',matrixUser:''}),
    userStatus:async()=>options.statusSequence?.[statusIndex++]??'active',
    userMatrixId:async value=>options.matrixId?.[value.masUser]??({TEAMMANAGER:managerUserId,MEMBER:memberUserId,
      REMOVED:removedUserId}[value.masUser]??'@unknown:team-room.test'),
    session:async action=>{sessions.push(action);if(action==='revoke')return null;
      if(options.provider==='throw')throw Error('provider down');
      if(options.provider==='503')throw new MatrixAuthorityError(503,undefined,undefined,undefined,'mas_unavailable');
      if(options.provider==='malformed')return {errors:[{title:'provider down'}]};
      return {data:{id:options.provider==='bad-session'?'bad session':sessionId,attributes:{
        access_token:options.provider==='bad-token'?'':options.provider==='short-token'?'short-but-not-empty':'manager-access-token-0123456789abcdef',
        expires_at:new Date(Date.now()+60_000).toISOString()}}};},
  };
  const rpc=async(name:string,args:Record<string,unknown>)=>{
    calls.push({name,args});
    if(name==='company_channel_room_reset_unknown_create_v18')return options.recoveryResult??{
      schemaVersion:9,companyId:company,channelId:channel,abandonedAttemptId:attempt,
      attemptId:'73000000-0000-4000-8000-000000000013',state:'new',
    };
    assert.equal(args.p_controller,controller);
    assert.equal(args.p_credential_digest??args.p_digest,credentialDigest(bearer));
    if(options.roomError?.name===name)
      throw new MatrixAuthorityError(409,undefined,undefined,undefined,options.roomError.reason);
    if(name==='company_channel_manager_assignment')
      return options.assignmentAfterRotate&&sessions.includes('rotate')?options.assignmentAfterRotate:binding;
    if(name==='company_channel_work_v11')return options.work??{schemaVersion:1,managerAssignmentEpoch:1,channels:[{
      companyId:company,channelId:channel,attemptId:attempt,managerAssignmentEpoch:1,roomState:'reconciling',action:'reconcile',
    }],nextCursor:null};
    if(name==='company_conversation_room_work_v12')return options.conversationWork??{schemaVersion:2,assignmentEpoch:1,
      items:[{companyId:company,target:conversationTarget}],nextCursor:null};
    if(name==='company_conversation_room_lifecycle_v12'){
      if(options.conversationLifecycleResult!==undefined)return options.conversationLifecycleResult;
      const input=args.p_input as {operation?:string};
      if(input.operation==='begin_create')return conversationLifecycle({operation:'begin_create',state:'unknown',createAllowed:true});
      if(input.operation==='bind')return conversationLifecycle({operation:'bind',state:'bound',roomId:conversationRoomId,
        roomDigest:conversationRoomDigest});
      return conversationLifecycle();
    }
    if(name==='company_channel_room_lifecycle_v11'){
      const input=args.p_input as {operation?:string};
      if(input.operation==='plan'&&args.p_channel===options.unavailableChannel)throw new MatrixAuthorityError(503);
      assert.equal(args.p_company,company);assert.equal(args.p_channel,channel);
      if(input.operation==='plan'||input.operation==='invalidate')return currentPlan;
      if(input.operation==='begin-create')return {schemaVersion:1,attemptId:attempt,createAllowed:true};
      return currentPlan;
    }
    if(name==='company_channel_room_plan_v11')return exactRoomPlan(2);
    if(name==='company_room_target_plan_v12')return exactRoomPlan(3);
    if(name==='company_room_target_plan_v13')return exactRoomPlan(4);
    if(name==='company_room_target_plan_v14')return exactRoomPlan(5);
    if(name==='company_room_target_plan_v15')return exactRoomPlan(6);
    if(name==='company_channel_manager_session_retain'){assert.equal(args.p_executor,executor);
      if(options.retain==='throw')throw new MatrixAuthorityError(503);
      return {schemaVersion:1,retained:options.retain!=='fresh'};}
    if(name==='company_channel_manager_term_check')return {schemaVersion:1,held:true,assignmentEpoch:1};
    if(name==='company_channel_room_reconciled_v11')return exactReconciled(2);
    if(name==='company_room_target_reconciled_v12')return exactReconciled(3);
    if(name==='company_room_target_reconciled_v13')return exactReconciled(4);
    if(name==='company_room_target_reconciled_v14')return exactReconciled(5);
    if(name==='company_room_target_reconciled_v15')return exactReconciled(6);
    assert.equal(name,'company_channel_manager_controller');assert.equal(args.p_executor,executor);
    const input=args.p_input as {operation?:string;action?:string};
    if(input.operation==='lease-acquire')return {schemaVersion:1,held:true,executorId:executor,holderId:holder,
      leaseToken,leaseGeneration:1,assignmentEpoch:1,acquiredAt:Date.now()-100,expiresAt:Date.now()+90_000};
    if(input.operation==='custody-get')return {schemaVersion:1,executorId:executor,assignmentEpoch:1,
      storeGeneration:1,generation:1,sealed:'s'.repeat(64)};
    if(input.operation==='session-begin'){begins++;return {...binding,sessionOperationId:operationId,action:input.action,
      providerAllowed:!(options.staleBegin&&begins===1)};}
    if(input.operation==='session-commit'){
      if(options.commitThrows)throw new MatrixAuthorityError(503,undefined,undefined,undefined,'store_unavailable');
      return options.commit??{schemaVersion:1,committed:true,sessionState:'active'};}
    if(input.operation==='session-abandon')return {schemaVersion:1,abandoned:true,sessionState:'revoking'};
    if(input.operation==='session-revoked')return {schemaVersion:1,revoked:true,sessionState:'revoked'};
    throw Error(`unexpected ${input.operation}`);
  };
  return {calls,sessions,handle:matrixCompanyChannelRoomController({issuer},mas,rpc,()=>options.enabled!==false,
    ()=>options.conversations===true)};
}

test('assignment, work and room plan expose only the exact public channel-manager contract',async()=>{
  const f=fixture();
  const assigned=await f.handle(request('assignment'),['assignment']);
  assert.equal(assigned.status,200);const assignmentText=await assigned.text();
  assert.deepEqual(JSON.parse(assignmentText),{...assignment().manager,roomPlanVersions:['1','1.1','1.2','1.3','1.4','1.5']});
  assert.doesNotMatch(assignmentText,/TEAMMANAGER|TEAMROOMSESSION|_issuer|_sessionId/);

  const work=await f.handle(request('work'),['work']);
  assert.equal(work.status,200);assert.deepEqual(await work.json(),{schemaVersion:1,assignmentEpoch:1,items:[{
    companyId:company,channelId:channel,attemptId:attempt,state:'bound',companyGeneration:4,channelGeneration:2,
    activeHumans:[{principal:memberPrincipal,userId:memberUserId}],action:'reconcile',roomId,
  }],nextCursor:null});

  const planned=await f.handle(request('',{schemaVersion:1,operation:'plan',companyId:company,channelId:channel}),[]);
  assert.equal(planned.status,200);const planText=await planned.text();
  assert.deepEqual(JSON.parse(planText),{schemaVersion:1,companyId:company,channelId:channel,displayName:'General 团队',
    attemptId:attempt,state:'bound',companyGeneration:4,channelGeneration:2,assignmentEpoch:1,managerUserId,
    activeHumans:[{principal:memberPrincipal,userId:memberUserId}],
    excludedHumans:[{principal:removedPrincipal,userId:removedUserId}],posting:'open',roomId});
  assert.doesNotMatch(planText,/TEAMMANAGER|MEMBER|REMOVED|issuer/);
});
test('lost begin-create recovery is exact-attempt and requires an explicit provider-absence proof',async()=>{
  const f=fixture();
  const response=await f.handle(request('recover-create',{schemaVersion:9,companyId:company,channelId:channel,
    attemptId:attempt,providerAbsent:true}),['recover-create']);
  assert.equal(response.status,200);
  assert.deepEqual(await response.json(),{schemaVersion:9,companyId:company,channelId:channel,
    abandonedAttemptId:attempt,attemptId:'73000000-0000-4000-8000-000000000013',state:'new'});
  assert.deepEqual(f.calls.map(call=>call.name),[
    'company_channel_manager_assignment','company_channel_room_reset_unknown_create_v18',
  ]);
  assert.deepEqual(f.calls[1]?.args,{p_company:company,p_channel:channel,p_attempt:attempt,p_provider_absent:true});

  for(const body of [
    {schemaVersion:9,companyId:company,channelId:channel,attemptId:attempt,providerAbsent:false},
    {schemaVersion:9,companyId:company,channelId:channel,attemptId:attempt,providerAbsent:true,roomId},
  ]){
    const refused=fixture();
    assert.equal((await refused.handle(request('recover-create',body),['recover-create'])).status,400);
    assert.deepEqual(refused.calls.map(call=>call.name),['company_channel_manager_assignment']);
  }

  const leaking=fixture({recoveryResult:{schemaVersion:9,companyId:company,channelId:channel,
    abandonedAttemptId:attempt,attemptId:'73000000-0000-4000-8000-000000000013',state:'new',roomId}});
  const closed=await leaking.handle(request('recover-create',{schemaVersion:9,companyId:company,channelId:channel,
    attemptId:attempt,providerAbsent:true}),['recover-create']);
  assert.equal(closed.status,503);assert.doesNotMatch(await closed.text(),/general|roomId/u);
});
test('channel avatar and room-mention plans do not wait for the company conversation launch flags',async()=>{
  const off=fixture();
  const assigned=await off.handle(request('assignment'),['assignment']);
  assert.deepEqual((await assigned.json()).roomPlanVersions,['1','1.1','1.2','1.3','1.4','1.5']);
  // A 1.2+ manager also polls conversation work. With conversations off there is none: an empty
  // page, no conversation SQL, and the conversation lifecycle and target plans stay refused.
  const work=await off.handle(request('conversation-work'),['conversation-work']);
  assert.equal(work.status,200);
  assert.deepEqual(await work.json(),{schemaVersion:2,assignmentEpoch:1,items:[],nextCursor:null});
  assert.equal((await off.handle(request('conversation-work',undefined,'?cursor=a&cursor=b'),['conversation-work'])).status,400);
  assert.equal((await off.handle(request('conversation',{schemaVersion:2,operation:'plan',companyId:company,
    target:conversationTarget,assignmentEpoch:1}),['conversation'])).status,503);
  const conversationPlan=await off.handle(request('plan',{schemaVersion:5,companyId:company,target:conversationTarget,
    assignmentEpoch:1}),['plan']);
  assert.equal(conversationPlan.status,409);
  assert.ok(!off.calls.some(call=>call.name.startsWith('company_conversation_')));

  const avatar=await off.handle(request('plan',{schemaVersion:4,companyId:company,target,assignmentEpoch:1}),['plan']);
  assert.equal(avatar.status,200);assert.deepEqual(await avatar.json(),exactRoomPlan(4));
  const mention=await off.handle(request('plan',{schemaVersion:5,companyId:company,target,assignmentEpoch:1}),['plan']);
  assert.equal(mention.status,200);assert.deepEqual(await mention.json(),exactRoomPlan(5));
});

test('conversation discovery and crash-safe lifecycle are advertised and routed only with both launch flags',async()=>{

  const f=fixture({conversations:true});
  const assigned=await f.handle(request('assignment'),['assignment']);
  assert.deepEqual(await assigned.json(),{...assignment().manager,roomPlanVersions:['1','1.1','1.2','1.3','1.4','1.5']});
  const work=await f.handle(request('conversation-work'),['conversation-work']);
  assert.equal(work.status,200);assert.deepEqual(await work.json(),{schemaVersion:2,assignmentEpoch:1,
    items:[{companyId:company,target:conversationTarget}],nextCursor:null});
  assert.deepEqual(f.calls.find(call=>call.name==='company_conversation_room_work_v12')?.args,
    {p_controller:controller,p_digest:credentialDigest(bearer),p_after_company:null,p_after_conversation:null});

  const planBody={schemaVersion:2,operation:'plan',companyId:company,target:conversationTarget,assignmentEpoch:1};
  const planned=await f.handle(request('conversation',planBody),['conversation']);
  assert.equal(planned.status,200);assert.deepEqual(await planned.json(),conversationLifecycle());
  const lifecycleBase={schemaVersion:2,companyId:company,target:conversationTarget,attemptId:attempt,
    planGeneration:2,assignmentEpoch:1,holderId:holder,leaseToken};
  const begun=await f.handle(request('conversation',{...lifecycleBase,operation:'begin_create'}),['conversation']);
  assert.deepEqual(await begun.json(),conversationLifecycle({operation:'begin_create',state:'unknown',createAllowed:true}));
  const bound=await f.handle(request('conversation',{...lifecycleBase,operation:'bind',roomId:conversationRoomId,
    roomDigest:conversationRoomDigest}),['conversation']);
  assert.deepEqual(await bound.json(),conversationLifecycle({operation:'bind',state:'bound',roomId:conversationRoomId,
    roomDigest:conversationRoomDigest}));
  const lifecycleCalls=f.calls.filter(call=>call.name==='company_conversation_room_lifecycle_v12');
  assert.equal(lifecycleCalls.length,3);
  assert.deepEqual(lifecycleCalls.map(call=>(call.args.p_input as {operation:string}).operation),
    ['plan','begin_create','bind']);

  const leaking=fixture({conversations:true,conversationLifecycleResult:{...conversationLifecycle(),_private:'secret'}});
  const refused=await leaking.handle(request('conversation',planBody),['conversation']);
  assert.equal(refused.status,503);assert.doesNotMatch(await refused.text(),/secret|_private/);
});

test('room-plan routes preserve pinned bodies and carry the sibling fence into the SQL transaction',async()=>{
  const f=fixture();
  const v11=await f.handle(request('plan',{schemaVersion:2,companyId:company,channelId:channel,assignmentEpoch:1}),['plan']);
  assert.equal(v11.status,200);assert.deepEqual(await v11.json(),exactRoomPlan(2));
  const v12=await f.handle(request('plan',{schemaVersion:3,companyId:company,target,assignmentEpoch:1}),['plan']);
  assert.equal(v12.status,200);assert.deepEqual(await v12.json(),exactRoomPlan(3));
  const v13=await f.handle(request('plan',{schemaVersion:4,companyId:company,target,assignmentEpoch:1}),['plan']);
  assert.equal(v13.status,200);assert.deepEqual(await v13.json(),exactRoomPlan(4));
  const v14=await f.handle(request('plan',{schemaVersion:5,companyId:company,target,assignmentEpoch:1}),['plan']);
  assert.equal(v14.status,200);assert.deepEqual(await v14.json(),exactRoomPlan(5));
  const body={schemaVersion:3,companyId:company,target,planGeneration:2,invitedMemberRefs:[memberRef],
    bannedMemberRefs:[removedRef],witnessedPossibleGrantUserIds:[removedUserId],metadataRevision:2,policyWitness,
    fence:{assignmentEpoch:1,holderId:holder,leaseToken}};
  const accepted=await f.handle(request('reconciled',body),['reconciled']);
  assert.equal(accepted.status,200);assert.deepEqual(await accepted.json(),exactReconciled(3));
  const mutation=f.calls.find(call=>call.name==='company_room_target_reconciled_v12');
  assert.deepEqual(mutation?.args.p_input,{schemaVersion:3,companyId:company,target,planGeneration:2,
    invitedMemberRefs:[memberRef],bannedMemberRefs:[removedRef],witnessedPossibleGrantUserIds:[removedUserId],
    metadataRevision:2,policyWitness,fence:{assignmentEpoch:1,holderId:holder,leaseToken}});

  const avatarBody={...body,schemaVersion:4,avatarRevision:3};
  const avatarAccepted=await f.handle(request('reconciled',avatarBody),['reconciled']);
  assert.equal(avatarAccepted.status,200);assert.deepEqual(await avatarAccepted.json(),exactReconciled(4));
  const avatarMutation=f.calls.find(call=>call.name==='company_room_target_reconciled_v13');
  assert.deepEqual(avatarMutation?.args.p_input,avatarBody);
  const mentionBody={...avatarBody,schemaVersion:5,roomMentionUserIds:[memberUserId]};
  const mentionAccepted=await f.handle(request('reconciled',mentionBody),['reconciled']);
  assert.equal(mentionAccepted.status,200);assert.deepEqual(await mentionAccepted.json(),exactReconciled(5));
  const mentionMutation=f.calls.find(call=>call.name==='company_room_target_reconciled_v14');
  assert.deepEqual(mentionMutation?.args.p_input,mentionBody);

  const v15=await f.handle(request('plan',{schemaVersion:6,companyId:company,target,assignmentEpoch:1}),['plan']);
  assert.equal(v15.status,200);assert.deepEqual(await v15.json(),exactRoomPlan(6));
  const moderationBody={...mentionBody,schemaVersion:6,announcement:true,postingUserIds:[memberUserId]};
  const moderationAccepted=await f.handle(request('reconciled',moderationBody),['reconciled']);
  assert.equal(moderationAccepted.status,200);assert.deepEqual(await moderationAccepted.json(),exactReconciled(6));
  const moderationMutation=f.calls.find(call=>call.name==='company_room_target_reconciled_v15');
  assert.deepEqual(moderationMutation?.args.p_input,moderationBody);
});

test('room plan and reconciliation conflicts use the pinned typed error envelope',async()=>{
  for(const [reason,name,path,body] of [
    ['stale_plan','company_channel_room_plan_v11','plan',{schemaVersion:2,companyId:company,channelId:channel,assignmentEpoch:1}],
    ['plan_too_large','company_channel_room_plan_v11','plan',{schemaVersion:2,companyId:company,channelId:channel,assignmentEpoch:1}],
    ['participant_digest_mismatch','company_channel_room_plan_v11','plan',{schemaVersion:2,companyId:company,channelId:channel,assignmentEpoch:1}],
    ['witness_incomplete','company_channel_room_reconciled_v11','reconciled',{schemaVersion:2,companyId:company,channelId:channel,
      planGeneration:2,invitedMemberRefs:[memberRef],bannedMemberRefs:[removedRef],
      witnessedPossibleGrantUserIds:[removedUserId],metadataRevision:2,policyWitness,
      fence:{assignmentEpoch:1,holderId:holder,leaseToken}}],
  ] as const){
    const f=fixture({roomError:{name,reason}});const response=await f.handle(request(path,body),[path]);
    assert.equal(response.status,409);assert.deepEqual(await response.json(),{error:'matrix_409',details:{reason}});
  }
  const unsupported=fixture();const response=await unsupported.handle(request('plan',{schemaVersion:3,companyId:company,
    target:{kind:'conversation',conversationId:channel,conversationKind:'dm',participantSetDigest:'a'.repeat(64)},
    assignmentEpoch:1}),['plan']);
  assert.equal(response.status,409);assert.deepEqual(await response.json(),
    {error:'matrix_409',details:{reason:'unsupported_target_kind'}});
});

test('room reconciliation rejects stale or non-unique transport fences before any mutation',async()=>{
  for(const body of [
    {schemaVersion:2,companyId:company,channelId:channel,planGeneration:2,invitedMemberRefs:[memberRef],
      bannedMemberRefs:[removedRef],witnessedPossibleGrantUserIds:[removedUserId],metadataRevision:2,policyWitness,
      fence:{assignmentEpoch:2,holderId:holder,leaseToken}},
    {schemaVersion:2,companyId:company,channelId:channel,planGeneration:2,invitedMemberRefs:[memberRef],
      bannedMemberRefs:[removedRef,removedRef],witnessedPossibleGrantUserIds:[removedUserId],metadataRevision:2,policyWitness,
      fence:{assignmentEpoch:1,holderId:holder,leaseToken}},
  ]){
    const f=fixture();const response=await f.handle(request('reconciled',body),['reconciled']);
    assert.equal(response.status,body.fence.assignmentEpoch===2?403:400);
    assert.equal(f.calls.some(call=>call.name.includes('reconciled_v1')),false);
  }
});

test('work skips one temporarily unavailable channel without failing the global scan',async()=>{
  const channels=[unavailableChannel,channel].map((value,index)=>({companyId:company,channelId:value,
    attemptId:index===0?'73000000-0000-4000-8000-000000000012':attempt,managerAssignmentEpoch:1,
    roomState:'reconciling',action:'reconcile'}));
  const f=fixture({work:{schemaVersion:1,managerAssignmentEpoch:1,channels,nextCursor:null},unavailableChannel});
  const response=await f.handle(request('work'),['work']);
  assert.equal(response.status,200);
  assert.deepEqual(await response.json(),{schemaVersion:1,assignmentEpoch:1,items:[{
    companyId:company,channelId:channel,attemptId:attempt,state:'bound',companyGeneration:4,channelGeneration:2,
    activeHumans:[{principal:memberPrincipal,userId:memberUserId}],action:'reconcile',roomId,
  }],nextCursor:null});
});

test('work does not collapse an entirely unavailable page into a false empty success',async()=>{
  const work={schemaVersion:1,managerAssignmentEpoch:1,channels:[{companyId:company,channelId:unavailableChannel,
    attemptId:'73000000-0000-4000-8000-000000000012',managerAssignmentEpoch:1,
    roomState:'reconciling',action:'reconcile'}],nextCursor:null};
  const f=fixture({work,unavailableChannel});
  assert.equal((await f.handle(request('work'),['work'])).status,503);
});

test('a locked current human is omitted, added to exclusions, and invalidates ready state',async()=>{
  const f=fixture({privatePlan:plan({roomState:'ready',reconciledAuthorityGeneration:4}),
    statusSequence:['active','locked','active']});
  const response=await f.handle(request('',{schemaVersion:1,operation:'plan',companyId:company,channelId:channel}),[]);
  assert.equal(response.status,200);const body=await response.json() as Record<string,unknown>;
  assert.equal(body.state,'bound');assert.deepEqual(body.activeHumans,[]);
  assert.deepEqual(body.excludedHumans,[{principal:memberPrincipal,userId:memberUserId},
    {principal:removedPrincipal,userId:removedUserId}]);
  assert.ok(f.calls.some(call=>(call.args.p_input as {operation?:string}|undefined)?.operation==='invalidate'));
});

test('lease, custody and immutable room mutations map only the closed SQL shapes',async()=>{
  const f=fixture();
  const lease=await f.handle(request(`${executor}/lease`,{schemaVersion:1,operation:'acquire',assignmentEpoch:1,holderId:holder}),
    [executor,'lease']);
  assert.equal(lease.status,200);assert.equal((await lease.json() as {state:string}).state,'held');
  const custody=await f.handle(request(`${executor}/custody`,{schemaVersion:1,operation:'get',assignmentEpoch:1,
    holderId:holder,leaseToken,storeGeneration:1}),[executor,'custody']);
  assert.equal(custody.status,200);assert.equal((await custody.json() as {sealedCiphertext:string}).sealedCiphertext,'s'.repeat(64));

  const begun=await f.handle(request('',{schemaVersion:1,operation:'begin_create',companyId:company,channelId:channel,
    attemptId:attempt,companyGeneration:4,channelGeneration:2,assignmentEpoch:1,holderId:holder,leaseToken}),[]);
  assert.equal(begun.status,200);assert.equal((await begun.json() as {createAllowed:boolean}).createAllowed,true);
  const reconciled=await f.handle(request('',{schemaVersion:1,operation:'reconciled',companyId:company,channelId:channel,
    attemptId:attempt,companyGeneration:4,channelGeneration:2,assignmentEpoch:1,holderId:holder,leaseToken,roomId,
    reconciledCompanyGeneration:4,reconciledChannelGeneration:2,
    activeHumans:[{principal:memberPrincipal,userId:memberUserId}],bannedHumanPrincipals:[removedPrincipal],
    policyWitness:'d'.repeat(64)}),[]);
  assert.equal(reconciled.status,200);
  const mutation=[...f.calls].reverse().find(call=>(call.args.p_input as {operation?:string}|undefined)?.operation==='reconciled');
  assert.deepEqual(mutation?.args.p_input,{operation:'reconciled',attemptId:attempt,authorityGeneration:4,
    channelGeneration:2,managerAssignmentEpoch:1,holderId:holder,leaseToken,roomId,
    memberPrincipals:[memberPrincipal],excludedPrincipals:[removedPrincipal],channelState:'active',policyWitness:'d'.repeat(64)});
});

test('session commits once and releases a validated token only after the fresh MAS and SQL fences',async()=>{
  const f=fixture();
  const response=await f.handle(request(`${executor}/session`,{schemaVersion:1,operation:'rotate',assignmentEpoch:1,
    holderId:holder,leaseToken,storeGeneration:1}),[executor,'session']);
  assert.equal(response.status,200);const body=await response.text();assert.match(body,/manager-access-token/);
  assert.deepEqual(f.sessions,['rotate']);
  assert.deepEqual(f.calls.filter(call=>call.name==='company_channel_manager_controller').map(call=>(call.args.p_input as {operation:string}).operation),
    ['session-begin','session-commit']);
});

const managerOperations=(f:ReturnType<typeof fixture>)=>f.calls.map(call=>call.name==='company_channel_manager_controller'?
  (call.args.p_input as {operation:string}).operation:call.name);
const rotateBody={schemaVersion:1,operation:'rotate',assignmentEpoch:1,holderId:holder,leaseToken,storeGeneration:1};

test('an unknown-outcome rotation keeps the live manager session, so channel admissions never stop',async()=>{
  const warn=console.warn;const lines:string[]=[];console.warn=(line:string)=>void lines.push(line);
  try{
    for(const [options,status,code] of [
      [{provider:'throw'},503,'provider_internal'],[{provider:'503'},503,'provider_mas_unavailable'],
      [{provider:'malformed'},503,'provider_response_invalid'],[{provider:'bad-token'},503,'provider_response_invalid'],
      [{provider:'short-token'},503,'provider_response_invalid'],
      [{commitThrows:true},503,'commit_refused'],
      [{assignmentAfterRotate:{...assignment({assignmentEpoch:2})}},403,'authority_changed'],
    ] as const){
      lines.length=0;const f=fixture(options as Parameters<typeof fixture>[0]);
      const response=await f.handle(request(`${executor}/session`,rotateBody),[executor,'session']);
      assert.equal(response.status,status,code);
      assert.doesNotMatch(await response.text(),/manager-access-token|TEAMROOMSESSION/);
      assert.deepEqual(f.sessions,['rotate'],`${code}: the live manager session is never revoked`);
      const operations=managerOperations(f);
      assert.ok(!operations.includes('session-abandon')&&!operations.includes('session-revoked'),code);
      assert.deepEqual(f.calls.find(call=>call.name==='company_channel_manager_session_retain')?.args.p_input,
        {schemaVersion:1,operationId,sessionId,stale:false},code);
      assert.deepEqual(lines,[`[company-channel-manager] session_rotation_kept code=${code} retain=retained operation=${operationId}`]);
    }
  }finally{console.warn=warn;}
});

test('a known post-issuance withdrawal of the manager revokes the exact session',async()=>{
  // The CI seam: the manager's MAS identity is locked after the rotated token was issued.
  const f=fixture({statusSequence:['active','locked']});
  const response=await f.handle(request(`${executor}/session`,rotateBody),[executor,'session']);
  assert.equal(response.status,403);assert.doesNotMatch(await response.text(),/manager-access-token|TEAMROOMSESSION/);
  assert.deepEqual(f.sessions,['rotate','revoke']);
  const operations=managerOperations(f);
  assert.ok(operations.includes('session-abandon')&&operations.includes('session-revoked'));
  assert.ok(!operations.includes('company_channel_manager_session_retain'));
});

test('a rotate left pending by a dead request is taken over only once SQL proves it stale',async()=>{
  const f=fixture({staleBegin:true});
  const response=await f.handle(request(`${executor}/session`,rotateBody),[executor,'session']);
  assert.equal(response.status,200);
  assert.deepEqual(managerOperations(f),['company_channel_manager_assignment','session-begin',
    'company_channel_manager_session_retain','session-begin','company_channel_manager_assignment','session-commit']);
  const fresh=fixture({staleBegin:true,retain:'fresh'});
  assert.equal((await fresh.handle(request(`${executor}/session`,rotateBody),[executor,'session'])).status,503);
  assert.deepEqual(fresh.sessions,[]);
});

test('a known malformed create is still abandoned and revoked without leaking provider material',async()=>{
  const f=fixture({provider:'bad-token',privateAssignment:{...assignment({sessionState:'absent',trustState:'pending',
    custodyGeneration:0}),_sessionId:null}});
  const response=await f.handle(request(`${executor}/session`,{...rotateBody,operation:'create'}),[executor,'session']);
  assert.equal(response.status,503);assert.doesNotMatch(await response.text(),/manager-access-token|TEAMROOMSESSION/);
  assert.deepEqual(f.sessions,['create','revoke']);
  const operations=managerOperations(f);
  assert.ok(operations.includes('session-abandon'));assert.ok(operations.includes('session-revoked'));
});

test('an unknown create failure is retained as recovery-needed without inventing a revocable session',async()=>{
  const f=fixture({provider:'throw',privateAssignment:{...assignment({sessionState:'absent',trustState:'pending',
    custodyGeneration:0}),_sessionId:null}});
  const response=await f.handle(request(`${executor}/session`,{schemaVersion:1,operation:'create',assignmentEpoch:1,
    holderId:holder,leaseToken,storeGeneration:1}),[executor,'session']);
  assert.equal(response.status,503);assert.deepEqual(f.sessions,['create']);
  const abandon=f.calls.find(call=>(call.args.p_input as {operation?:string}|undefined)?.operation==='session-abandon');
  assert.equal((abandon?.args.p_input as {sessionId?:unknown}).sessionId,null);
});

test('well-formed stale manager epochs and store generations are denied, not reported as malformed',async()=>{
  for(const [resource,body] of [
    ['lease',{schemaVersion:1,operation:'acquire',assignmentEpoch:2,holderId:holder}],
    ['custody',{schemaVersion:1,operation:'get',assignmentEpoch:1,holderId:holder,leaseToken,storeGeneration:2}],
    ['session',{schemaVersion:1,operation:'rotate',assignmentEpoch:2,holderId:holder,leaseToken,storeGeneration:1}],
  ] as const){
    const f=fixture();const response=await f.handle(request(`${executor}/${resource}`,body),[executor,resource]);
    assert.equal(response.status,403);assert.deepEqual(await response.json(),{errcode:'matrix_denied',reason:'denied'});
    assert.deepEqual(f.calls.map(call=>call.name),['company_channel_manager_assignment']);
    assert.deepEqual(f.sessions,[]);
  }
});

test('disabled, browser-mixed, query, malformed and overfull provider responses fail closed',async()=>{
  const disabled=fixture({enabled:false});assert.equal((await disabled.handle(request('assignment'),['assignment'])).status,503);
  const mixed=fixture();assert.equal((await mixed.handle(request('assignment',undefined,'',{'x-atum-company':company}),['assignment'])).status,400);
  const queried=fixture();assert.equal((await queried.handle(request('assignment',undefined,'?x=1'),['assignment'])).status,400);
  const malformed=fixture();assert.equal((await malformed.handle(request('',{schemaVersion:1,operation:'plan',companyId:company,
    channelId:channel,extra:true}),[])).status,400);
  const malformedBody=await malformed.handle(request('',{schemaVersion:1,operation:'plan',companyId:company,
    channelId:channel,extra:true}),[]);
  assert.deepEqual(await malformedBody.json(),{errcode:'matrix_invalid',reason:'invalid'});
  const overflow=fixture({work:{schemaVersion:1,managerAssignmentEpoch:1,channels:Array.from({length:101},()=>({
    companyId:company,channelId:channel,attemptId:attempt,managerAssignmentEpoch:1,roomState:'reconciling',action:'reconcile',
  })),nextCursor:null}});
  assert.equal((await overflow.handle(request('work'),['work'])).status,503);
});
