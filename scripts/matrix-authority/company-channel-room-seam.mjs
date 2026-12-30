#!/usr/bin/env node
// Disposable T1 proof: controller HTTP -> synthetic MAS -> service-role SQL.
// Matrix effects are represented by an immutable synthetic room witness; no
// homeserver, model gateway, wallet, or production provider is contacted.
import assert from 'node:assert/strict';
import {randomBytes,randomUUID} from 'node:crypto';
import pg from 'pg';
import {credentialDigest} from '../../apps/shell/src/lib/cloud-execution-authority.ts';
import {matrixRpcError} from '../../apps/shell/src/lib/matrix-authority.ts';
import {matrixCompanyChannelRoomController} from '../../apps/shell/src/lib/matrix-company-channel-room-controller.ts';

const url=process.env.ATUM_COMPANY_PROOF_DATABASE_URL;
assert.ok(url,'Explicitly disposable ATUM_COMPANY_PROOF_DATABASE_URL required');
assert.ok(['localhost','127.0.0.1','[::1]'].includes(new URL(url).hostname),'loopback proof only');
const db=new pg.Client({connectionString:url,statement_timeout:10_000});
const second=new pg.Client({connectionString:url,statement_timeout:10_000});
const nonce=randomUUID(),suffix=nonce.replaceAll('-',''),issuer=`https://company-channel-room-seam.invalid/${nonce}`;
const token=randomBytes(32).toString('base64url'),controller=randomUUID(),people=[],companies=[];
const roomId=`!channel-${suffix}:company-channel-room.invalid`,roomDigest='a'.repeat(64),policyWitness='b'.repeat(64);
const query=async(sql,args=[]) => (await db.query(sql,args)).rows[0]?.r;
const direct=(client,sql,args=[]) => client.query(sql,args).then(result=>result.rows[0]?.r);
let managerPrincipal;

await db.connect();
try {
  await second.connect();
  for(const role of ['owner','member']) people.push(await query('select atum.matrix_resolve_principal($1,$2) r',[issuer,`${role}${suffix}`]));
  const [owner,member]=people;
  await db.query('set role service_role');await second.query('set role service_role');
  for(const [person,user] of [[owner,'@owner:company-channel-room.invalid'],[member,'@member:company-channel-room.invalid']])
    await query('select atum.matrix_human_user_record($1,$2,$3,$4) r',[person.principal,issuer,person.subject,user]);
  const workspace=(actor,operation,company,input)=>query('select atum.company_workspace_command($1,$2,$3,$4) r',
    [actor,operation,company,input]);
  const created=await workspace(owner.principal,'create',null,{requestId:randomUUID(),displayName:'Channel room seam'});
  const company=created.company.id;companies.push(company);
  const createdChannel=await query('select atum.company_channel_command($1,$2,$3,$4,$5) r',
    [owner.principal,'create',company,null,{requestId:randomUUID(),displayName:'General 团队'}]);
  const channel=createdChannel.channel.id;
  await workspace(owner.principal,'invite',company,{requestId:randomUUID(),memberPrincipal:member.principal,role:'member'});
  const invitation=(await workspace(member.principal,'list',null,{})).invitations[0];
  await workspace(member.principal,'accept',company,{requestId:randomUUID(),invitationId:invitation.id});
  const channelGeneration=Number(createdChannel.channel.channelGeneration);
  await query('select atum.company_channel_command_v14($1,$2,$3,$4) r',[member.principal,company,channel,
    {requestId:randomUUID(),operation:'join',expectedChannelGeneration:channelGeneration}]);
  await db.query('reset role');
  await db.query('insert into atum_private.cloud_controllers(id) values($1)',[controller]);
  await db.query('insert into atum_private.cloud_controller_credentials(controller,digest) values($1,$2)',
    [controller,credentialDigest(token)]);
  await db.query('set role service_role');
  const assigned=await query('select atum.company_channel_manager_assign($1,$2,$3,$4,$5) r',
    [controller,credentialDigest(token),issuer,`TEAMMANAGER${suffix.slice(0,20)}`,'@manager:company-channel-room.invalid']);
  managerPrincipal=assigned.managerPrincipal;

  const statuses=new Map([[`TEAMMANAGER${suffix.slice(0,20)}`,'active'],[owner.subject,'active'],[member.subject,'active']]);
  const matrixIds=new Map([[`TEAMMANAGER${suffix.slice(0,20)}`,'@manager:company-channel-room.invalid'],
    [owner.subject,'@owner:company-channel-room.invalid'],[member.subject,'@member:company-channel-room.invalid']]);
  const masCalls=[];let lockAfterRotate=false;
  const mas={
    async introspect(){throw Error('channel manager never introspects a browser bearer');},
    async agentUser(){throw Error('channel manager identity is operator assigned');},
    async userStatus(binding){return statuses.get(binding.masUser)??'deactivated';},
    async userMatrixId(binding){return matrixIds.get(binding.masUser)??'@unknown:company-channel-room.invalid';},
    async session(action,binding){
      masCalls.push(action);
      if(action==='revoke')return null;
      if(lockAfterRotate&&action==='rotate')statuses.set(`TEAMMANAGER${suffix.slice(0,20)}`,'locked');
      return {data:{id:action==='rotate'?binding.sessionId:`TEAMROOM${suffix}`,
        attributes:{access_token:`never-log-${randomBytes(24).toString('base64url')}`,
          expires_at:new Date(Date.now()+30*60_000).toISOString()}}};
    },
  };
  const allowed={
    company_channel_manager_assignment:['p_controller','p_credential_digest'],
    company_channel_manager_controller:['p_controller','p_credential_digest','p_executor','p_input'],
    company_channel_manager_session_retain:['p_controller','p_credential_digest','p_executor','p_input'],
    company_channel_manager_term_check:['p_controller','p_credential_digest','p_executor','p_assignment_epoch','p_holder','p_lease_token'],
    company_channel_work_v11:['p_controller','p_credential_digest','p_after_rank','p_after_company','p_after_channel'],
    company_channel_room_lifecycle_v11:['p_controller','p_credential_digest','p_company','p_channel','p_input'],
    company_room_target_plan_v12:['p_controller','p_digest','p_company','p_target','p_epoch'],
    company_room_target_reconciled_v12:['p_controller','p_digest','p_company','p_target','p_input'],
  };
  const rpc=client=>async(name,args)=>{
    assert.ok(Object.hasOwn(allowed,name),'adapter cannot invoke another SQL capability');
    assert.deepEqual(Object.keys(args),allowed[name]);
    try{return await direct(client,`select atum.${name}(${allowed[name].map((_,i)=>`$${i+1}`).join(',')}) r`,Object.values(args));}
    catch(error){throw matrixRpcError(error);}
  };
  const handlers=[matrixCompanyChannelRoomController({issuer},mas,rpc(db),()=>true),
    matrixCompanyChannelRoomController({issuer},mas,rpc(second),()=>true)];
  const request=async(index,path,body,queryString='')=>{
    const response=await handlers[index](new Request(`https://company-channel-room-seam.invalid/api/matrix/v1/cloud/controller/company-channel-rooms/${path}${queryString}`,{
      method:body===undefined?'GET':'POST',headers:{authorization:`Bearer ${token}`,'x-atum-controller':controller,
        ...body===undefined?{}:{'content-type':'application/json'}},...body===undefined?{}:{body:JSON.stringify(body)}}),
      path?path.split('/'):[]);
    const text=await response.text();return {status:response.status,text,body:JSON.parse(text)};
  };
  const assignmentResponse=await request(0,'assignment');
  assert.equal(assignmentResponse.status,200,assignmentResponse.text);
  const assignment=assignmentResponse.body;
  assert.equal(assignment.role,'shared_sdk_channel_room_manager');
  assert.equal(assignment.capabilityProfile,'team_space_channel_rooms_only');
  assert.deepEqual(assignment.roomPlanVersions,['1','1.1','1.2','1.3','1.4','1.5']);
  assert.doesNotMatch(JSON.stringify(assignment),/TEAMMANAGER|sessionId|issuer|accessToken/);

  const holderA=randomUUID(),holderB=randomUUID();
  const leases=await Promise.all([request(0,`${assignment.executorId}/lease`,{schemaVersion:1,operation:'acquire',
    assignmentEpoch:assignment.assignmentEpoch,holderId:holderA}),request(1,`${assignment.executorId}/lease`,{
    schemaVersion:1,operation:'acquire',assignmentEpoch:assignment.assignmentEpoch,holderId:holderB})]);
  assert.deepEqual(leases.map(value=>value.body.state).sort(),['free','held'],'two controllers obtain only one manager lease');
  const held=leases.find(value=>value.body.state==='held').body;
  const term={assignmentEpoch:assignment.assignmentEpoch,holderId:held.holderId,leaseToken:held.leaseToken,
    storeGeneration:assignment.storeGeneration};
  const session=await request(0,`${assignment.executorId}/session`,{schemaVersion:1,operation:'create',...term});
  assert.equal(session.status,200);assert.match(session.body.accessToken,/^never-log-/);assert.deepEqual(masCalls,['create']);
  const custody=await request(0,`${assignment.executorId}/custody`,{schemaVersion:1,operation:'put',...term,
    sealedCiphertext:'A'.repeat(64)});
  assert.equal(custody.status,200);assert.equal(custody.body.state,'published');

  // The negotiated lifecycle scan does not collapse an unmapped admission into
  // empty or unavailable work. Its exact 1.2 plan will carry that admission as
  // unresolved while still allowing independent exclusion effects.
  const unmapped=await query('select atum.matrix_resolve_principal($1,$2) r',[issuer,`unmapped${suffix}`]);people.push(unmapped);
  const unmappedCompany=(await workspace(unmapped.principal,'create',null,{requestId:randomUUID(),displayName:'No Matrix yet'})).company.id;
  companies.push(unmappedCompany);
  const work=await request(0,'work');assert.equal(work.status,200,work.text);
  assert.ok(work.body.items.some(item=>item.companyId===unmappedCompany&&item.action==='create'),
    'an unmapped company remains explicit pending work on the negotiated roster path');
  // The default channel is a second work item; the channel this proof created is one of them.
  assert.ok(work.body.items.some(item=>item.channelId===channel&&item.action==='create'));
  let plan=(await request(0,'',{schemaVersion:1,operation:'plan',companyId:company,channelId:channel})).body;
  assert.equal(plan.state,'new');assert.equal(plan.displayName,'General 团队');assert.equal(plan.activeHumans.length,2);
  const mutationBase={schemaVersion:1,companyId:company,channelId:channel,attemptId:plan.attemptId,
    companyGeneration:plan.companyGeneration,channelGeneration:plan.channelGeneration,assignmentEpoch:plan.assignmentEpoch,
    holderId:held.holderId,leaseToken:held.leaseToken};
  const first=await request(0,'',{...mutationBase,operation:'begin_create'});
  const replay=await request(1,'',{...mutationBase,operation:'begin_create'});
  assert.equal(first.body.createAllowed,true);assert.equal(replay.body.createAllowed,false,
    'lost room-create reply is recovered instead of issuing a second create');
  assert.equal((await request(0,'',{...mutationBase,operation:'bind',roomId,roomDigest})).status,200);
  const target={kind:'channel',channelId:channel};
  const reconcile=async()=>{
    const exact=(await request(0,'plan',{schemaVersion:3,companyId:company,target,
      assignmentEpoch:assignment.assignmentEpoch}));
    assert.equal(exact.status,200,exact.text);
    const roomPlan=exact.body;
    const accepted=await request(0,'reconciled',{schemaVersion:3,companyId:company,target,
      planGeneration:roomPlan.planGeneration,
      invitedMemberRefs:roomPlan.desiredRecipients.map(value=>value.memberRef),
      bannedMemberRefs:[...new Set(roomPlan.exclusions.filter(value=>value.userId!==undefined).map(value=>value.memberRef))],
      witnessedPossibleGrantUserIds:[...new Set(roomPlan.possibleGrants.map(value=>value.userId))].sort(),
      metadataRevision:roomPlan.metadata.metadataRevision,policyWitness,
      fence:{assignmentEpoch:assignment.assignmentEpoch,holderId:held.holderId,leaseToken:held.leaseToken}});
    assert.equal(accepted.status,200,accepted.text);
    return accepted.body;
  };
  assert.equal((await reconcile()).state,'complete');
  assert.equal((await query('select atum.company_channel_command($1,$2,$3,$4,$5) r',
    [owner.principal,'read',company,channel,{}])).room.state,'ready');

  await workspace(owner.principal,'remove-member',company,{requestId:randomUUID(),memberPrincipal:member.principal});
  assert.rejects(query('select atum.company_channel_command($1,$2,$3,$4,$5) r',
    [member.principal,'read',company,channel,{}]),/matrix_denied/);
  const removalPlan=(await request(0,'plan',{schemaVersion:3,companyId:company,target,
    assignmentEpoch:assignment.assignmentEpoch})).body;
  assert.deepEqual(removalPlan.exclusions.map(value=>value.principal),[member.principal]);
  assert.equal((await reconcile()).state,'complete');
  const removed=(await workspace(owner.principal,'read',company,{})).members
    .find(value=>value.principal===member.principal)?.state;
  assert.equal(removed,'removed','the real HTTP controller witness atomically completes removal');

  lockAfterRotate=true;
  const rotated=await request(0,`${assignment.executorId}/session`,{schemaVersion:1,operation:'rotate',...term});
  assert.equal(rotated.status,403);assert.doesNotMatch(rotated.text,/never-log-/);
  assert.deepEqual(masCalls,['create','rotate','revoke'],'known post-issuance withdrawal revokes the exact session');
  console.log('COMPANY_CHANNEL_ROOM_SEAM_OK: singleton lease/session/custody, bounded work, lost-create recovery, immutable v1 bind, channel target plan, in-transaction live-term fence, exact roster, verified ban, ready state, and atomic removal completion; no Matrix/model/wallet call');
} finally {
  await db.query('reset role').catch(()=>{});await second.query('reset role').catch(()=>{});await second.end().catch(()=>{});
  if(companies.length){
    await db.query('delete from atum_private.company_member_removal_channels where company=any($1::uuid[])',[companies]).catch(()=>{});
    await db.query('delete from atum_private.company_channel_rooms where company=any($1::uuid[])',[companies]).catch(()=>{});
    await db.query('delete from atum_private.company_channel_requests where company=any($1::uuid[])',[companies]).catch(()=>{});
    await db.query('delete from atum_private.company_channels where company=any($1::uuid[])',[companies]).catch(()=>{});
    await db.query('delete from atum_private.company_requests where result_company=any($1::uuid[])',[companies]).catch(()=>{});
    await db.query('delete from atum_private.company_project_members where company=any($1::uuid[])',[companies]).catch(()=>{});
    await db.query('delete from atum_private.company_projects where company=any($1::uuid[])',[companies]).catch(()=>{});
    await db.query('delete from atum_private.company_memberships where company=any($1::uuid[])',[companies]).catch(()=>{});
    await db.query('delete from atum_private.company_workspaces where principal=any($1::uuid[])',[companies]).catch(()=>{});
    await db.query("update atum.principals set state='suspended' where id=any($1::uuid[])",[companies]).catch(()=>{});
  }
  await db.query('delete from atum_private.company_channel_manager_custody').catch(()=>{});
  await db.query('delete from atum_private.company_channel_manager').catch(()=>{});
  if(managerPrincipal){await db.query('delete from atum.principal_identities where principal=$1',[managerPrincipal]).catch(()=>{});
    await db.query("update atum.principals set state='suspended' where id=$1",[managerPrincipal]).catch(()=>{});}
  await db.query('delete from atum_private.cloud_controller_credentials where controller=$1',[controller]).catch(()=>{});
  await db.query('delete from atum_private.cloud_controllers where id=$1',[controller]).catch(()=>{});
  if(companies.length){
    // New company-owned tables must not turn best-effort fixture cleanup into a
    // permanent leak. The append-only board graph is deleted only by the final
    // workspace cascade; every other company-keyed table is removed child-first.
    let pending=(await db.query(`select c.table_name t from information_schema.columns c
      join information_schema.tables t on t.table_schema=c.table_schema and t.table_name=c.table_name and t.table_type='BASE TABLE'
      where c.table_schema='atum_private' and c.column_name='company' and c.data_type='uuid'
        and c.table_name not in ('company_memberships','company_workspaces')
        and c.table_name not like 'company_board%'`)).rows.map(row=>row.t);
    while(pending.length){
      const refused=[];
      for(const table of pending){
        await db.query(`delete from atum_private.${table} where company=any($1::uuid[])`,[companies])
          .catch(error=>{if(error.code!=='23503')throw error;refused.push(table);});
      }
      if(refused.length===pending.length)throw new Error(`channel proof cleanup cannot order deletes: ${refused.join(',')}`);
      pending=refused;
    }
    await db.query('delete from atum_private.company_memberships where company=any($1::uuid[])',[companies]);
    await db.query('delete from atum_private.company_workspaces where principal=any($1::uuid[])',[companies]);
    await db.query("update atum.principals set state='suspended' where id=any($1::uuid[])",[companies]);
  }
  const ids=people.map(person=>person.principal);
  if(ids.length){await db.query('delete from atum_private.human_matrix_users where principal=any($1::uuid[])',[ids]).catch(()=>{});
    await db.query('delete from atum.principal_identities where principal=any($1::uuid[])',[ids]).catch(()=>{});
    await db.query("update atum.principals set state='suspended' where id=any($1::uuid[])",[ids]).catch(()=>{});}
  await db.end();
}
