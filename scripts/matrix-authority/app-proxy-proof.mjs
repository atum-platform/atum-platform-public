// Runs against the canonical, consented two-owner app fixture, never production.
import assert from 'node:assert/strict'
import { randomUUID } from 'node:crypto'
import { appProviderProof } from './app-provider-proof.mjs'

export async function appProxyProof(sql,queryAsync,{owner,peer,app,version,linked}) {
  const q=value=>value===null?'null':`'${String(typeof value==='object'?JSON.stringify(value):value).replaceAll("'","''")}'`
  const statement=(name,args)=>`begin; set local role service_role;
    select coalesce(to_jsonb(atum.${name}(${args.map(q).join(',')})),'null'::jsonb); commit;`
  const rpc=(name,args)=>JSON.parse(sql(statement(name,args)).trim())
  const issuer='https://mas.example.test'
  // MAS user IDs have the same compact shape the domain handler validates.
  const actors=[owner,peer].map((who,index)=>({who,user:`@proxy-${randomUUID()}:example.test`,mas:`proxy${randomUUID().replaceAll('-', '')}`,executor:randomUUID(),index}))
  for(const actor of actors) {
    actor.agent=rpc('matrix_assign_app_proxy',[actor.who,app,issuer,actor.mas,actor.user])
    assert.equal(rpc('matrix_assign_app_proxy',[actor.who,app,issuer,actor.mas,actor.user]),actor.agent)
    assert.throws(()=>rpc('matrix_resolve_principal',[issuer,actor.mas]),/matrix_denied/)
    assert.throws(()=>rpc('matrix_assign_app_proxy',[actor.who,app,issuer,`${actor.mas}other`,actor.user]),/matrix_conflict/)
    assert.throws(()=>rpc('matrix_app_executor_begin',[actor.who,app,randomUUID(),actor.executor,'enroll']),/matrix_denied/)
    actor.binding=rpc('matrix_app_executor_begin',[actor.who,app,version,actor.executor,'enroll'])
    assert.equal(actor.binding.action,'create')
    assert.equal(actor.binding.agentPrincipal,actor.agent)
    assert.equal(actor.binding.userId,actor.user)
    assert.equal(actor.binding.appId,app)
    assert.equal(actor.binding.appVersionId,version)
    assert.equal(actor.binding.linkEpoch,1)
    assert.throws(()=>rpc('matrix_app_executor_begin',[actor.who,app,version,actor.executor,'enroll']),/matrix_pending/)
    assert.equal(rpc('matrix_executor_finish',[actor.who,actor.executor,actor.binding.operationId,
      `ProxySession${actor.index}`,new Date(Date.now()+3500000).toISOString()]),true)
  }
  const [a,b]=actors
  assert.notEqual(a.agent,b.agent); assert.notEqual(a.binding.installationId,b.binding.installationId)
  assert.equal(a.binding.installationId,linked.installation_id)
  const input={operation:'claim',executorId:a.executor,roomId:'!proxy:example.test',eventId:'$addressed',requestHash:'a'.repeat(64),senderDevice:'OWNER-DEVICE'}
  const invoke=(actor,patch={},targetApp=app)=>rpc('matrix_app_invocation',[actor.who,targetApp,{...input,executorId:actor.executor,...patch},version])
  const claim=invoke(a)
  assert.equal(claim.capability,'app-turn'); assert.equal(claim.owner,owner); assert.equal(claim.payer,owner)
  assert.equal(claim.agentPrincipal,a.agent); assert.equal(claim.linkEpoch,1); assert.equal(claim.appVersionId,version)
  assert.equal(invoke(a).invocationId,claim.invocationId)
  assert.throws(()=>invoke(b,{executorId:a.executor}),/matrix_denied/)
  assert.throws(()=>invoke(a,{},randomUUID()),/matrix_denied/)
  assert.throws(()=>rpc('matrix_app_invocation',[owner,app,input,randomUUID()]),/matrix_denied/,'registry approval version cannot race the SQL grant')
  assert.throws(()=>rpc('matrix_invocation',[owner,input]),/matrix_denied/,'Hermes endpoint cannot use app executor')
  assert.throws(()=>invoke(a,{requestHash:'b'.repeat(64)}),/matrix_denied/)
  assert.throws(()=>invoke(a,{owner:peer}),/matrix_invalid/)
  assert.throws(()=>invoke(a,{operation:'dispatch',senderDevice:'OTHER',invocationId:claim.invocationId}),/matrix_denied/)
  const dispatch={...input,operation:'dispatch',invocationId:claim.invocationId}
  const outcomes=await Promise.all([queryAsync(statement('matrix_app_invocation',[owner,app,dispatch,version])),
    queryAsync(statement('matrix_app_invocation',[owner,app,dispatch,version]))])
  assert.equal(outcomes.filter(r=>r.code===0).length,1,JSON.stringify(outcomes))
  assert.match(outcomes.find(r=>r.code!==0).stderr,/matrix_denied/,'the durable row fence rejects the competing dispatch')
  assert.equal(invoke(a).state,'dispatched','unknown result is never replay permission')
  assert.throws(()=>invoke(a,{operation:'dispatch',invocationId:claim.invocationId}),/matrix_denied/)
  const done=invoke(a,{operation:'complete',invocationId:claim.invocationId})
  assert.equal(invoke(a,{operation:'complete',invocationId:claim.invocationId}).transactionId,done.transactionId)
  invoke(a,{operation:'published',invocationId:claim.invocationId,publishedEvent:'$reply'})
  assert.throws(()=>invoke(a,{operation:'published',invocationId:claim.invocationId,publishedEvent:'$wrong'}),/matrix_denied/)
  const recover=who=>rpc('matrix_app_invocation_result',[who,app,input.roomId,input.eventId,input.requestHash])
  assert.equal(recover(owner).publishedEvent,'$reply'); assert.deepEqual(recover(peer),{state:'unknown'})
  assert.deepEqual(rpc('matrix_invocation_result',[owner,input.roomId,input.eventId,input.requestHash]),{state:'unknown'})
  // Same event can target two different app proxies; one cannot claim the other's fence.
  assert.notEqual(invoke(b).invocationId,claim.invocationId)
  await appProviderProof(sql, queryAsync, { owner, peer, app, version, actor: a, input, invoke: patch => invoke(a, patch) })

  const pending=randomUUID()
  const late=rpc('matrix_app_executor_begin',[owner,app,version,pending,'enroll'])
  const unfinished=invoke(a,{eventId:'$unfinished'})
  // Mimic the canonical epoch transition in a rollback-only transaction: its
  // real installation trigger must fence both active and unknown creates.
  sql(`begin; update atum.app_installations set link_epoch=link_epoch+1 where id=${q(linked.installation_id)};
    do $$ begin
      if exists(select 1 from atum.matrix_executors where id in (${q(a.executor)},${q(pending)}) and state<>'revoking')
        then raise exception 'withdrawal did not fence'; end if;
    end $$; rollback;`)
  // Actual disconnect followed by a late known session is separately exercised
  // without disrupting the caller's connection fixture by rolling back.
  const lateResult=sql(`begin; select atum.matrix_member_disconnect_app_account(${q(owner)},${q(app)});
    select jsonb_build_object('accepted',atum.matrix_executor_finish(${q(owner)},${q(pending)},${q(late.operationId)},'LateProxySession',clock_timestamp()+interval '1 hour')); rollback;`)
  assert.equal(JSON.parse(lateResult.trim().split('\n').at(-1)).accepted,false)
  assert.equal(invoke(a,{eventId:'$unfinished'}).invocationId,unfinished.invocationId)

  // App version replacement is a durable fence even when the previous version
  // is restored; fresh executors (not old credentials) are required.
  const next=randomUUID()
  sql(`insert into atum.app_versions(id,app_id,version,runtime_kind,protocol_version,config_digest,status,conformance_status,conformance_evidence_digest)
    values(${q(next)},${q(app)},'proxy-proof','internal',2,repeat('5',64),'approved','passed',repeat('6',64));
    update atum.apps set active_version_id=${q(next)} where id=${q(app)};
    update atum.apps set active_version_id=${q(version)} where id=${q(app)};`)
  assert.throws(()=>invoke(a,{eventId:'$unfinished',operation:'dispatch',invocationId:unfinished.invocationId}),/matrix_denied/)
  assert.throws(()=>invoke(a,{operation:'complete',invocationId:claim.invocationId}),/matrix_denied/)
  assert.throws(()=>rpc('matrix_app_executor_begin',[owner,app,version,a.executor,'enroll']),/matrix_denied/)
  assert.equal(recover(owner).publishedEvent,'$reply','read-only result survives withdrawal')
  assert.equal(rpc('matrix_executor_finish',[owner,pending,late.operationId,'LateProxySession',new Date(Date.now()+3500000).toISOString()]),false)
  const revoked=rpc('matrix_app_executor_begin',[owner,app,null,pending,'revoke'])
  assert.equal(revoked.action,'revoke'); assert.equal(revoked.sessionId,'LateProxySession')
  rpc('matrix_executor_revoked',[owner,pending,'LateProxySession'])
  assert.equal(rpc('matrix_app_executor_begin',[owner,app,null,pending,'revoke']).action,'done')
  assert.ok(rpc('matrix_app_proxy_revocations',[owner,app]).executors.includes(a.executor))
  assert.ok(!rpc('matrix_app_proxy_revocations',[peer,app]).executors.includes(a.executor))

  async function whileIdentityHeld(shared,work) {
    const name=`proxy-lock-${randomUUID()}`
    const hold=queryAsync(`set application_name=${q(name)}; begin;
      select pg_advisory_xact_lock${shared?'_shared':''}(atum_private.app_owner_lock_key('identity',${q(app)},null,${q(owner)}));
      select pg_sleep(2); commit;`)
    const deadline=Date.now()+5000
    while(sql(`select exists(select 1 from pg_stat_activity where application_name=${q(name)} and wait_event='PgSleep')`).trim()!=='t') {
      assert.ok(Date.now()<deadline,'identity holder must reach its locked sleep')
      await new Promise(resolve=>setTimeout(resolve,30))
    }
    await work()
    const result=await hold; assert.equal(result.code,0,result.stderr)
  }
  const fresh=randomUUID(); let freshBegin
  await whileIdentityHeld(true,async()=>{
    const result=await queryAsync(`set statement_timeout='1s'; ${statement('matrix_app_executor_begin',[owner,app,version,fresh,'enroll'])}`)
    assert.equal(result.code,0,result.stderr); freshBegin=JSON.parse(result.stdout.trim())
    const finished=await queryAsync(`set statement_timeout='1s'; ${statement('matrix_executor_finish',
      [owner,fresh,freshBegin.operationId,'FreshProxySession',new Date(Date.now()+3500000).toISOString()])}`)
    assert.equal(finished.code,0,finished.stderr); assert.equal(JSON.parse(finished.stdout.trim()),true)
  })
  await whileIdentityHeld(false,async()=>{
    const result=await queryAsync(`set statement_timeout='1s'; ${statement('matrix_app_executor_begin',[owner,app,null,a.executor,'revoke'])}`)
    assert.equal(result.code,0,result.stderr); assert.equal(JSON.parse(result.stdout.trim()).action,'revoke')
  })
  const unknown=randomUUID()
  const unknownBegin=rpc('matrix_app_executor_begin',[owner,app,version,unknown,'enroll'])
  console.log('Matrix app proxies: isolated same-app owners, shared fence, once-only dispatch, recovery, withdrawal/late finish and version replacement PASS')
  return async(phase)=>{
    if(phase==='before') {
      assert.equal(sql(`select state from atum.matrix_executors where id=${q(fresh)}`).trim(),'active')
      assert.equal(sql(`select state from atum.matrix_executors where id=${q(unknown)}`).trim(),'creating')
      return
    }
    assert.equal(sql(`select state from atum.matrix_executors where id=${q(fresh)}`).trim(),'revoking')
    let state=rpc('matrix_app_proxy_revocations',[owner,app])
    assert.ok(state.executors.includes(fresh)); assert.equal(state.unknownPending,1)
    assert.ok(!state.executors.includes(unknown),'unknown creates cannot occupy the known-session drain batch')
    assert.equal(rpc('matrix_executor_finish',[owner,unknown,unknownBegin.operationId,'UnknownNowKnown',new Date(Date.now()+3500000).toISOString()]),false)
    state=rpc('matrix_app_proxy_revocations',[owner,app])
    assert.ok(state.executors.includes(unknown)); assert.equal(state.unknownPending,0)
    console.log('Real committed disconnect fences active/creating proxies; late known session becomes drainable; normal reader/revoke overlaps PASS')
  }
}
