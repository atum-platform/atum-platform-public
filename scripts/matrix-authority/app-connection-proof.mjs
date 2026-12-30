// Actual SQL authority + actual protocol parser/signatures. No hosted mutation.
import assert from 'node:assert/strict'
import { createHash, generateKeyPairSync, randomBytes, randomUUID, sign, verify } from 'node:crypto'
import { appLaunchSigningInput, parseAppLaunchEnvelope } from '@atum/protocol/app-launch'

export async function appConnectionProof(sql, queryAsync, connectedProof) {
  const q = value => value === null ? 'null' : `'${String(value).replaceAll("'", "''")}'`
  const json = statement => JSON.parse(sql(statement).trim())
  const rpc = (name, args, role='service_role') => json(`begin; set local role ${role};
    select coalesce(to_jsonb(atum.${name}(${args.map(q).join(',')})),'null'::jsonb); commit;`)
  for (const name of ['matrix_app_connection_state(uuid,uuid)',
    'matrix_issue_app_link_initiation_v2(uuid,uuid,text,text,text,text,integer,integer)',
    'matrix_redeem_app_claim(uuid,uuid,text,text,uuid)',
    'matrix_issue_app_launch_code(uuid,uuid,text,integer,text,text,text)',
    'matrix_issue_app_launch_code_for_version(uuid,uuid,uuid,text,integer,text,text,text)',
    'matrix_member_disconnect_app_account(uuid,uuid)']) {
    assert.equal(sql(`select has_function_privilege('service_role','atum.${name}','EXECUTE')
      and not has_function_privilege('anon','atum.${name}','EXECUTE')
      and not has_function_privilege('authenticated','atum.${name}','EXECUTE')`).trim(),'t')
  }
  assert.equal(sql(`select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace
    where n.nspname='atum_private' and p.proname like '%_owned'
    and (has_function_privilege('service_role',p.oid,'EXECUTE') or has_function_privilege('anon',p.oid,'EXECUTE'))`).trim(),'0')
  const hash = () => createHash('sha256').update(randomBytes(32)).digest('hex')
  const app = randomUUID(); const version = randomUUID()
  const owner = rpc('matrix_resolve_principal',['https://mas.example.test',randomUUID()]).principal
  const peer = rpc('matrix_resolve_principal',['https://mas.example.test',randomUUID()]).principal
  const authCount = sql('select count(*) from auth.users').trim()
  sql(`insert into atum.apps(id,slug,display_name,verification_tier)
    values('${app}','matrix-cycle-${app}','Matrix cycle','unverified');
    insert into atum.app_versions(id,app_id,version,runtime_kind,protocol_version,config_digest,
      status,conformance_status,conformance_evidence_digest)
    values('${version}','${app}','1.0.0','internal',2,repeat('1',64),'approved','passed',repeat('2',64));
    update atum.apps set active_version_id='${version}',status='active',launch_policy='linked_only',connection_required=true where id='${app}';
    insert into atum.app_claim_return_uris(app_id,app_version_id,return_uri)
      values('${app}','${version}','https://moon.example/linked');`)
  rpc('configure_app_launch_eligibility',[app,true,'Matrix disposable proof',false])
  sql(`select atum.set_app_launch_endpoint_enabled(atum.register_app_launch_endpoint(
    '${app}','${version}','/atum/launch',array['chat'],
    atum.app_launch_declaration_digest('${app}','${version}','/atum/launch',array['chat'])),true);`)
  const key = generateKeyPairSync('ed25519'); const keyId = `matrix-proof-${randomUUID()}`
  const rawPublic = key.publicKey.export({format:'der',type:'spki'}).subarray(-32).toString('base64url')
  rpc('register_app_launch_signing_key',[keyId,rawPublic])

  const connection = who => rpc('matrix_app_connection_state',[who,app])
  const attempts=new Map(); const returnCodes=new Map()
  const initiation = who => {
    const ticket=hash(); const attempt=hash()
    const start=rpc('matrix_issue_app_link_initiation_v2',[who,app,'desktop',ticket,attempt,
      `http://127.0.0.1:54321/atum/app-link/${randomBytes(32).toString('base64url')}`,120,1800])
    attempts.set(start.initiation_id,attempt); returnCodes.set(start.initiation_id,hash())
    assert.equal(rpc('bind_app_link_initiation',[ticket]),null,'v1 cannot bypass a principal provider-attempt check')
    assert.equal(rpc('bind_app_link_initiation_v2',[ticket,hash()]),null,'wrong provider attempt cannot bind')
    const binding=rpc('bind_app_link_initiation_v2',[ticket,attempt])
    assert.equal(binding.principal,who); assert.equal(binding.user_id,null)
    assert.equal(binding.initiation_id,start.initiation_id)
    assert.equal(rpc('bind_app_link_initiation_v2',[ticket,attempt]),null,'ticket is single-use')
    return start.initiation_id
  }
  const claimTokens=new Map()
  const claim = (external,init) => {
    const token=hash()
    const id=rpc(init ? 'create_bound_app_claim' : 'create_app_claim',[app,version,external,randomUUID(),600,
      'https://moon.example/linked',token,hash(),...(init ? [attempts.get(init)] : [])]).claim_id
    claimTokens.set(id,token); return id
  }
  const directRedeem = (claimId,who,init,digest=hash(),idempotency=randomUUID()) =>
    rpc('matrix_redeem_app_claim',[claimId,who,idempotency,digest,init])
  const redeem = (claimId, who, init) => {
    assert.equal(rpc('matrix_attach_app_claim',[claimTokens.get(claimId),returnCodes.get(init)]).initiation_id,init)
    return rpc('matrix_confirm_app_link',[who,app,init,returnCodes.get(init)])
  }
  const acknowledge = claimId => {
    // SQL fixture settles the same delivery receipt used by the real worker.
    // Not evidence of an actual network/provider acknowledgement.
    sql(`update atum.app_claim_lifecycle_outbox set delivered_at=clock_timestamp() where claim_id='${claimId}'`)
  }
  const external=randomBytes(32).toString('base64url')
  sql(`update atum.apps set connection_required=false,launch_policy='active_member' where id='${app}'`)
  assert.equal(connection(owner).connection_required,true,'Matrix readiness is required even when legacy shadow launch is allowed')
  sql(`update atum.apps set connection_required=true,launch_policy='linked_only' where id='${app}'`)
  sql(`delete from atum.app_launch_eligible_apps where app_id='${app}'`)
  assert.throws(()=>initiation(owner),/matrix_app_unavailable/,'unlisted app cannot initiate a provider link')
  rpc('configure_app_launch_eligibility',[app,true,'Matrix disposable proof',false])
  const init=initiation(owner); const peerInit=initiation(peer); const c=claim(external,init)
  assert.equal(connection(owner).state,'never_linked')
  assert.throws(()=>directRedeem(c,owner,null),/link_initiation_required/)
  assert.throws(()=>directRedeem(c,owner,peerInit),/link_initiation_account_mismatch/)
  assert.equal(sql(`select count(*) from atum.app_installations where app_id='${app}'`).trim(),'0',
    'wrong actor leaves no partial installation, link or claim redemption')
  const attached=rpc('matrix_attach_app_claim',[claimTokens.get(c),returnCodes.get(init)])
  assert.equal(attached?.initiation_id,init,sql(`select jsonb_build_object('claim_status',c.status,
    'bound',i.state,'attempt_matches',c.link_attempt_hash=i.provider_attempt_hash,
    'fresh',c.created_at>=i.bound_at,'has_return',i.return_redirect_uri is not null)
    from atum.app_claims c,atum.app_link_initiations i where c.id='${c}' and i.id='${init}'`))
  assert.equal(rpc('matrix_app_link_status',[owner,app]).step,'awaiting_confirmation')
  assert.equal(connection(owner).state,'never_linked','browser attachment grants nothing')
  assert.throws(()=>directRedeem(c,owner,init),/matrix_return_denied/)
  const linked=rpc('matrix_confirm_app_link',[owner,app,init,returnCodes.get(init)])
  const idempotency=`matrix-confirm:${init}`
  const digest=sql(`select request_digest from atum.app_claim_idempotency where claim_id='${c}' and operation='claim.redeem'`).trim()
  assert.equal(linked.replay,false)
  assert.equal(directRedeem(c,owner,null,digest,idempotency).replay,true)
  assert.throws(()=>directRedeem(c,peer,peerInit,digest,idempotency),/matrix_claim_not_attached/)
  assert.equal(connection(owner).readiness,'pending')
  assert.equal(sql(`select consent_source from atum.app_link_initiations where id='${init}'`).trim(),'user_confirmation')
  assert.equal(sql(`select count(*) from atum.app_identity_events where app_id='${app}' and principal='${owner}'`).trim(),'3',
    'creation and link receipts retain principal attribution')
  assert.equal(sql('select count(*) from auth.users').trim(),authCount,'linking never creates a shadow Auth user')

  const launch = (who=owner, codeHash=hash()) => ({codeHash,...rpc('matrix_issue_app_launch_code_for_version',
    [who,app,version,'chat',1,codeHash,'https://atum.example','https://moon.example'])})
  assert.throws(()=>launch(),/app_launch_not_linked/,'unacknowledged link cannot launch')
  acknowledge(c)
  assert.equal(connection(owner).readiness,'ready')
  assert.throws(()=>rpc('matrix_issue_app_launch_code_for_version',
    [owner,app,randomUUID(),'chat',1,hash(),'https://atum.example','https://moon.example']),/matrix_app_version_changed/)
  assert.throws(()=>launch(peer),/app_launch_not_linked/,'a second principal cannot borrow the owner link')
  assert.throws(()=>rpc('matrix_issue_app_launch_code_for_version',
    [owner,app,version,'missing',1,hash(),'https://atum.example','https://moon.example']),/app_launch_route_unknown/)
  const nextVersion=randomUUID()
  sql(`insert into atum.app_versions(id,app_id,version,runtime_kind,protocol_version,config_digest,
    status,conformance_status,conformance_evidence_digest)
    values('${nextVersion}','${app}','2.0.0','internal',2,repeat('3',64),'approved','passed',repeat('4',64));`)
  const changed=await overlap('version',`update atum.apps set active_version_id='${nextVersion}' where id='${app}'`,
    ()=>queryAsync(`select atum.matrix_issue_app_launch_code_for_version('${owner}','${app}','${version}',
      'chat',1,'${hash()}','https://atum.example','https://moon.example')`))
  assert.notEqual(changed.code,0); assert.match(changed.stderr,/matrix_app_version_changed/)
  assert.equal(sql(`select count(*) from atum.app_launch_codes where app_id='${app}'`).trim(),'0',
    'stale intent, wrong owner, route and concurrent version change leave no launch row')
  sql(`update atum.apps set active_version_id='${version}' where id='${app}'`)
  console.log('Version-bound launch: wrong owner/route/version and overlapping repin refused PASS')
  const signed = who => {
    const pending=launch(who)
    const envelope=rpc('prepare_next_app_launch_envelope',[keyId],'atum_launch_signing_authority')
    assert.equal(envelope.launch_id,pending.launch_id)
    const signature=sign(null,appLaunchSigningInput(envelope.payload_utf8),key.privateKey).toString('base64url')
    assert.equal(rpc('store_app_launch_signature',[pending.launch_id,keyId,envelope.payload_utf8,signature],'atum_launch_signing_authority'),true)
    return {...pending,envelope,signature,key:randomUUID(),digest:hash()}
  }
  const redeemLaunch = item => rpc('redeem_app_launch_code',[app,item.codeHash,item.key,item.digest])
  const authorized = item => rpc('app_launch_session_authorized',[app,item.launch_id])
  const item=signed(owner)
  assert.equal(authorized(item),false,'signed code alone is not a session')
  const redeemed=redeemLaunch(item)
  assert.equal(redeemed.outcome,'redeemed'); assert.equal(redeemed.replay,false)
  const parsed=parseAppLaunchEnvelope(redeemed.wire,{
    issuer:'https://atum.example',audience:'https://moon.example',appId:app,appVersionId:version,routeId:'chat',now:new Date(),
    verify:(bytes,signature,id)=>id===keyId && verify(null,bytes,key.publicKey,Buffer.from(signature,'base64url')),
  })
  assert.equal(parsed.payload.subject.pairwise_subject,linked.pairwise_subject)
  assert.equal(parsed.payload.subject.installation_id,linked.installation_id)
  assert.equal(parsed.payload.subject.link_epoch,1)
  assert.equal(parsed.payload.subject.link_state,'linked')
  assert.ok(!item.envelope.payload_utf8.includes(owner) && !item.envelope.payload_utf8.includes(peer),
    'the actual signed partner bytes contain no Atum or Matrix account identifier')
  assert.deepEqual(redeemLaunch(item).wire,redeemed.wire,'replay preserves exact envelope')
  assert.equal(redeemLaunch({...item,key:randomUUID()}).outcome,'invalid','new key cannot double-spend')
  assert.equal(authorized(item),true)
  sql(`update atum.app_launch_eligible_apps set cohort_gated=true where app_id='${app}'`)
  assert.throws(()=>launch(),/app_launch_not_in_cohort/)
  assert.equal(authorized(item),false); assert.equal(redeemLaunch(item).outcome,'invalid')
  sql(`update atum.app_launch_eligible_apps set cohort_gated=false where app_id='${app}'`)
  sql(`update atum.apps set launch_policy='disabled' where id='${app}'`)
  assert.equal(authorized(item),false); assert.equal(redeemLaunch(item).outcome,'invalid')
  sql(`update atum.apps set launch_policy='linked_only' where id='${app}'`)
  sql(`update atum.app_launch_endpoints set enabled=false where app_id='${app}'`)
  assert.equal(redeemLaunch(item).outcome,'invalid')
  sql(`update atum.app_launch_endpoints set enabled=true where app_id='${app}'`)

  // The peer stays connected while the owner disconnects. Same UUID in Auth
  // is a third actor, not authority over the principal's receipts or ticket.
  const peerClaim=claim(randomBytes(32).toString('base64url'),peerInit)
  redeem(peerClaim,peer,peerInit); acknowledge(peerClaim)
  const proxyAfterDisconnect=connectedProof ? await connectedProof(sql,queryAsync,{owner,peer,app,version,linked,connection}) : null
  sql(`insert into auth.users(id,email,email_confirmed_at) values('${owner}','cycle-collision@example.test',now());
    select atum.ensure_account_membership('${owner}',decode(repeat('63',32),'hex'),null,1);`)
  assert.throws(()=>rpc('redeem_app_claim',[c,owner,idempotency,digest]),/claim_reserved/)
  const autoClaim=claim(randomBytes(32).toString('base64url')); const autoInit=initiation(owner)
  assert.throws(()=>rpc('autocomplete_app_claim',[autoClaim,owner,randomUUID(),hash(),autoInit,600]),
    /link_initiation_not_eligible/,'legacy autocomplete must reject a principal initiation before linking')
  assert.equal(sql(`select count(*) from atum.app_installations where app_id='${app}' and user_id='${owner}'`).trim(),'0')
  assert.equal(sql(`select status from atum.app_claims where id='${autoClaim}'`).trim(),'pending')
  assert.equal(sql(`select count(*) from atum.app_claim_lifecycle_outbox where claim_id='${autoClaim}'`).trim(),'0')
  assert.equal(sql(`select state from atum.app_link_initiations where id='${autoInit}'`).trim(),'bound')
  const waiting=signed(owner); const outstanding=initiation(owner)
  if (proxyAfterDisconnect) await proxyAfterDisconnect('before')
  assert.equal(rpc('matrix_member_disconnect_app_account',[owner,app]).state,'unlinked')
  if (proxyAfterDisconnect) await proxyAfterDisconnect()
  assert.equal(authorized(item),false); assert.equal(redeemLaunch(item).outcome,'invalid')
  assert.equal(redeemLaunch(waiting).outcome,'invalid')
  assert.equal(sql(`select state from atum.app_link_initiations where id='${outstanding}'`).trim(),'cancelled')
  assert.equal(connection(owner).cleanup,'pending'); assert.equal(connection(peer).readiness,'ready')
  assert.equal(rpc('matrix_member_disconnect_app_account',[owner,app]).state,'unlinked')
  const unlinkKey=sql(`select idempotency_key from atum.app_identity_events where app_id='${app}' and principal='${owner}' and event_type='link_unlinked'`).trim()
  assert.throws(()=>rpc('unlink_app_account',[app,owner,'member_disconnected',unlinkKey]),/permission denied/)
  assert.throws(()=>sql(`select atum.unlink_app_account('${app}','${owner}','member_disconnected',${q(unlinkKey)})`),
    /identity_event_idempotency_collision/,'legacy administrative caller cannot replay a principal receipt')
  assert.throws(()=>launch(),/app_launch_unlinked/)
  const reconnectInit=initiation(owner); const reconnect=claim(external,reconnectInit); redeem(reconnect,owner,reconnectInit); acknowledge(reconnect)
  assert.equal(connection(owner).installation_id,linked.installation_id)
  assert.equal(connection(owner).link_epoch,3)
  assert.equal(authorized(item),false,'reconnect does not revive an old session')
  const latest=signed(owner); assert.equal(redeemLaunch(latest).outcome,'redeemed')
  assert.equal(authorized(latest),true)

  // Deterministic overlap: wait until the holder actually reaches PgSleep,
  // after its mutation has acquired the identity lock. No timing-only guess.
  async function overlap(label,statement,contender) {
    // PostgreSQL truncates application_name to 63 bytes.
    const application=`mcycle-${label.slice(0,16)}-${randomUUID()}`
    const hold=queryAsync(`set application_name=${q(application)}; begin; ${statement}; select pg_sleep(3); commit;`)
    const deadline=Date.now()+5000
    while (sql(`select exists(select 1 from pg_stat_activity where application_name=${q(application)} and wait_event='PgSleep')`).trim()!=='t') {
      assert.ok(Date.now()<deadline,'holder must acquire authority before contention')
      await new Promise(resolve=>setTimeout(resolve,30))
    }
    const race=await contender()
    const result=await hold; assert.equal(result.code,0,result.stderr)
    return race
  }
  const peerLaunch=signed(peer)
  const result=await overlap('withdraw',`select atum.matrix_member_disconnect_app_account('${peer}','${app}')`,
    ()=>queryAsync(`select atum.redeem_app_launch_code('${app}','${peerLaunch.codeHash}','${peerLaunch.key}','${peerLaunch.digest}')`))
  assert.equal(result.code,0,result.stderr)
  assert.equal(JSON.parse(result.stdout).outcome,'unavailable','busy identity is retryable without spending code')
  assert.equal(redeemLaunch(peerLaunch).outcome,'invalid','after withdrawal retry is denied')
  const retryInit=initiation(peer); const retryClaim=claim(randomBytes(32).toString('base64url'),retryInit)
  assert.equal(rpc('matrix_attach_app_claim',[claimTokens.get(retryClaim),returnCodes.get(retryInit)]).initiation_id,retryInit)
  const retrySql=`select atum.matrix_confirm_app_link('${peer}','${app}','${retryInit}','${returnCodes.get(retryInit)}')`
  const duplicate=await overlap('same-claim',retrySql,()=>queryAsync(retrySql))
  assert.equal(duplicate.code,0,duplicate.stderr)
  assert.equal(JSON.parse(duplicate.stdout).replay,true,'concurrent same-claim retry converges without needing new consent')
  assert.equal(sql(`select count(*) from atum.app_claim_lifecycle_outbox where claim_id='${retryClaim}'`).trim(),'1')
  acknowledge(retryClaim)
  const outboxBefore=sql(`select count(*) from atum.app_claim_lifecycle_outbox where app_id='${app}'`).trim()
  await overlap('suspension-reverse-lock',`select pg_advisory_xact_lock(atum_private.app_owner_lock_key('identity','${app}',null,'${owner}'))`,async()=>{
    const r=await queryAsync(`set statement_timeout='1s'; update atum.principals set state='suspended' where id='${owner}'`)
    assert.notEqual(r.code,0); assert.match(r.stderr,/matrix_principal_busy/,'suspension retries rather than deadlocking')
  })
  assert.equal(sql(`select state from atum.principals where id='${owner}'`).trim(),'active','busy suspension rolls back entirely')
  assert.equal(sql(`select count(*) from atum.app_claim_lifecycle_outbox where app_id='${app}'`).trim(),outboxBefore)
  const suspended=signed(owner)
  const cancelledInit=initiation(owner)
  await overlap('suspend',`update atum.principals set state='suspended' where id='${owner}'`,async()=>{
    const r=await queryAsync(`set statement_timeout='1s'; select atum.redeem_app_launch_code('${app}','${suspended.codeHash}','${suspended.key}','${suspended.digest}')`)
    assert.equal(r.code,0,r.stderr); assert.equal(JSON.parse(r.stdout).outcome,'unavailable')
  })
  assert.equal(sql(`select state from atum.app_link_initiations where id='${cancelledInit}'`).trim(),'cancelled')
  assert.equal(sql(`select state from atum.app_launch_codes where id='${suspended.launch_id}'`).trim(),'invalidated')
  assert.equal(authorized(latest),false)
  assert.throws(()=>launch(),/matrix_denied/)
  assert.equal(rpc('matrix_member_disconnect_app_account',[owner,app]).state,'unlinked','suspended principal may withdraw')
  assert.equal(connection(peer).readiness,'ready','other principal remains connected')
  assert.equal(sql(`select count(*) from atum.app_claim_lifecycle_outbox where app_id='${app}'
    and event_type='link.unlinked' and payload->>'reason'='membership_suspended'`).trim(),'1')
  sql(`update atum.principals set state='active' where id='${owner}'`)
  assert.equal(authorized(latest),false,'reactivation must not revive old app authority')
  assert.equal(connection(owner).cleanup,'pending')
  const freshInit=initiation(owner); const fresh=claim(external,freshInit); redeem(fresh,owner,freshInit); acknowledge(fresh)
  const afterSuspension=signed(owner)
  await overlap('legacy-reader',`select 1 from atum.apps where id='${app}' for update`,async()=>{
    const r=await queryAsync(`set statement_timeout='1s'; select atum.app_connection_state('${owner}','${app}')`)
    assert.equal(r.code,0,r.stderr)
    assert.equal(JSON.parse(r.stdout).state,'never_linked','legacy reader observes committed state without locking the shared app row')
  })
  await overlap('disable',`update atum.apps set status='disabled',disabled_at=now(),disabled_reason='race fixture' where id='${app}'`,async()=>{
    const r=await queryAsync(`set statement_timeout='1s'; select atum.redeem_app_launch_code('${app}','${afterSuspension.codeHash}','${afterSuspension.key}','${afterSuspension.digest}')`)
    assert.equal(r.code,0,r.stderr); assert.equal(JSON.parse(r.stdout).outcome,'unavailable')
  })
  assert.equal(authorized(latest),false)
  assert.equal(rpc('matrix_member_disconnect_app_account',[owner,app]).state,'unlinked','app disable must not prevent withdrawal')
  console.log('Matrix app cycle: ticket/claim/real signed launch/replay/session/reconnect/suspension/isolation + 6 deterministic races PASS')
}
