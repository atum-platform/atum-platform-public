-- Withdrawing Work after a launch. Runs inside the 0681 fixture, on its funded
-- turn `$base1` whose grant is redeemed and bound to thread-a / run-a. Every
-- case starts from that state in its own savepoint.
select is((select count(*)::int from pg_proc p where p.oid in (
    'atum.scoped_work_stop_route(text,text,text,text,uuid)'::regprocedure,
    'atum.scoped_work_withdrawn_targets(uuid,text,bigint,uuid)'::regprocedure,
    'atum.scoped_work_cleared_targets(uuid,bigint,uuid)'::regprocedure,
    'atum.scoped_work_reply_check(text,text,text,jsonb,jsonb)'::regprocedure)
  and p.prosecdef and p.proconfig = array['search_path=""']
  and has_function_privilege('service_role',p.oid,'EXECUTE')
  and not has_function_privilege('authenticated',p.oid,'EXECUTE')
  and not has_function_privilege('anon',p.oid,'EXECUTE')
  and not exists (select 1 from aclexplode(p.proacl) a where a.grantee = 0)),
  4,'only the service role reaches the four withdrawal functions');
select is((select count(*)::int from pg_proc p where p.pronamespace = 'atum_private'::regnamespace
  and p.proname in ('scoped_work_plan','scoped_work_turn_close','scoped_work_grants_cancelled',
    'scoped_work_consent_off','scoped_work_bound_route','scoped_work_targets')
  and p.proconfig = case when p.proname = 'scoped_work_consent_off'
    then array['search_path=pg_catalog, pg_temp'] else array['search_path=""'] end
  and (p.proname <> 'scoped_work_consent_off' or p.prosecdef)
  and not has_function_privilege('service_role',p.oid,'EXECUTE')
  and not has_function_privilege('authenticated',p.oid,'EXECUTE')
  and not exists (select 1 from aclexplode(p.proacl) a where a.grantee = 0)),
  6,'no application role can call the private helpers');

create function pg_temp.base_src() returns jsonb language sql as $$
  select jsonb_build_object('channelId',ch.id,'memberPrincipal',a.member,
    'admissionGeneration',a.generation,'channelGeneration',ch.generation,'threadRootEventId','$base',
    'readersProved',true,'originServerTs',(extract(epoch from clock_timestamp())*1000)::bigint)
  from atum_private.company_channels ch join atum_private.company_channel_admissions a on a.channel=ch.id
  where ch.id=current_setting('d0.channel')::uuid and a.member=current_setting('d0.owner')::uuid
$$;
create function pg_temp.fence_room() returns text language sql as $$
  select room from atum_private.company_turns where event='$base1'
$$;
create function pg_temp.fence_stop(g uuid, digest text default repeat('a',64),
  cred text default 'd0-company-runtime') returns jsonb language sql as $$
  select atum.scoped_work_stop_route(cred,pg_temp.fence_room(),'$base1',digest,g)
$$;
create function pg_temp.fence_check(i int, n int, payload text, k text default 'reply')
returns jsonb language sql as $$
  select atum.scoped_work_reply_check('d0-company-runtime',pg_temp.fence_room(),'$base1',pg_temp.base_src(),
    jsonb_build_object('capabilityDigest',repeat('a',64),'kind',k,'chunkIndex',i,'chunkCount',n,'payloadDigest',payload))
$$;
create function pg_temp.fence_settle(answered boolean) returns jsonb language sql as $$
  select atum.company_turn('d0-company-runtime',pg_temp.fence_room(),'$base1',null,'settle',
    jsonb_build_object('capabilityDigest',repeat('a',64),'answered',answered))
$$;
create function pg_temp.fence_off(p uuid) returns text language sql as $$
  select atum.device_service_work_account_consent_revoke(p,'{"operation":"work_account_consent_revoke"}'::jsonb)->>'revision'
$$;
create function pg_temp.fence_on(p uuid) returns text language sql as $$
  select atum.device_service_work_account_consent_set(p,
    '{"operation":"work_account_consent_set","alsoWhenScheduled":false}'::jsonb)->>'state'
$$;
-- state | cancelled | reason | thread | run | revoked
create function pg_temp.fence_grant(p uuid) returns text language sql as $$
  select state || '|' || (cancel_requested_at is not null) || '|' || coalesce(revoke_reason,'-') || '|'
    || coalesce(work_thread,'-') || '|' || coalesce(work_run,'-') || '|' || (revoked_at is not null)
  from atum_private.company_base_mac_grants where grant_id = p
$$;
-- state | disposition | notice | close reason | cancel reason
create function pg_temp.fence_turn(p uuid) returns text language sql as $$
  select state || '|' || disposition || '|' || coalesce(notice_kind,'-') || '|' || coalesce(close_reason,'-')
    || '|' || coalesce(cancel_reason,'-')
  from atum_private.company_turns where id = p
$$;
create function pg_temp.fence_paid() returns text language plpgsql as $$
declare r jsonb; m text; d text;
begin
  r := atum.company_turn_model_reserve(repeat('a',64),'fence-paid','nguyet-thuc',10);
  return (r->>'state') || ':' || coalesce(r->>'reason','');
exception when others then
  get stacked diagnostics m = message_text, d = pg_exception_detail;
  return m || ':' || coalesce(d,'');
end $$;

select pg_temp.relay(:'scoped_grant') as bound_route \gset
\set untouched 'redeemed|false|-|thread-a|run-a|false'
\set interrupted 'closing|notice|interrupted|work_withdrawn|-'
\set none '{"targets":[],"unavailable":0}'

-- 1. The Mac holder turns Work off for the whole account.
savepoint fence_account;
select is(pg_temp.fence_on(:'admin_id'),'on','another member turns Work on');
select pg_temp.fence_off(:'admin_id') as other_rev \gset
select is(pg_temp.fence_grant(:'scoped_grant'),:'untouched','and off again without touching this launch');
select pg_temp.fence_off(:'owner_id') as off_rev \gset
select is(:'off_rev'::bigint,:'other_rev'::bigint,'both people now hold the same revision number');
select is(pg_temp.fence_grant(:'scoped_grant'),'redeemed|true|work_account_off:' || :'off_rev' || '|thread-a|run-a|false',
  'the Mac holder turning Work off cancels the launch and keeps its target');
select is(pg_temp.fence_turn(:'turn_id'),:'interrupted','the unanswered turn ends with the interrupted notice');
select ok((select window_expires_at between clock_timestamp() + interval '50 seconds'
    and clock_timestamp() + interval '60 seconds' from atum_private.company_turns where id=:'turn_id'),
  'the notice may be published for 60 seconds');
select throws_ok(format('select pg_temp.relay(%L)',:'scoped_grant'),'P0001','matrix_denied','the launch can no longer be followed');
select is(pg_temp.fence_paid(),'denied:turn_closed','the ended turn cannot move to the company wallet');
select is(atum.scoped_work_withdrawn_targets(:'owner_id',null,:'off_rev'),
  jsonb_build_object('targets',jsonb_build_array(:'bound_route'::jsonb),'unavailable',0),
  'the withdrawal lists exactly the original launch target');
select is(atum.scoped_work_withdrawn_targets(:'owner_id',null,:'off_rev'::bigint + 1),:'none'::jsonb,
  'another revision lists nothing');
select is(atum.scoped_work_withdrawn_targets(:'admin_id',null,:'other_rev'),:'none'::jsonb,
  'the same revision number of another person lists nothing');
select is(atum.scoped_work_withdrawn_targets(:'owner_id','codex',:'off_rev'),:'none'::jsonb,
  'an account withdrawal is not listed as a plan pause');
select is(pg_temp.fence_on(:'owner_id'),'on','the Mac holder turns Work back on');
select throws_ok(format('select pg_temp.relay(%L)',:'scoped_grant'),'P0001','matrix_denied',
  'turning Work back on does not revive the launch');
select window_expires_at as notice_until from atum_private.company_turns where id=:'turn_id' \gset
select isnt(pg_temp.fence_off(:'owner_id'),:'off_rev'::text,'a second withdrawal has its own revision');
select is(pg_temp.fence_grant(:'scoped_grant'),'redeemed|true|work_account_off:' || :'off_rev' || '|thread-a|run-a|false',
  'and the first reason is kept');
select is((select window_expires_at from atum_private.company_turns where id=:'turn_id'),:'notice_until'::timestamptz,
  'without extending the notice');
select is(pg_temp.fence_stop(:'scoped_grant'),:'bound_route'::jsonb,'the agent can still ask for the same stop target');
select is(pg_temp.fence_check(0,1,repeat('1',64)),'{"kind":"blocked","receipt":{"state":"closed"}}'::jsonb,
  'a reply is refused');
select is(pg_temp.fence_check(0,1,repeat('9',64),'notice')#>>'{receipt,state}','closed','so is an invented notice');
select is(pg_temp.fence_check(0,1,(select payload_digest from atum_private.company_turn_notice_lines
    where notice_kind='interrupted' limit 1),'notice') - 'receipt' || jsonb_build_object('state',
  pg_temp.fence_check(0,1,(select payload_digest from atum_private.company_turn_notice_lines
    where notice_kind='interrupted' limit 1),'notice')#>>'{receipt,state}'),
  '{"kind":"ordinary","state":"checked"}'::jsonb,'only the standard interrupted notice is released, as an ordinary check');
select is(pg_temp.fence_settle(true),'{"state":"settled","publication":"notice","noticeKind":"interrupted"}'::jsonb,
  'a late answer cannot become a reply');
select is((atum.company_turns_sweep()->>'settled')::int,1,'the usual sweep settles the hold');
select ok(exists (
  select 1 from atum_private.company_turns t
  join ledger.holds h on h.id=t.hold
  join atum_private.company_funding_reservations fr on fr.id=t.funding_reservation
  where t.id=:'turn_id' and t.state='settled' and t.ceiling > 0 and t.charged=0 and t.released=t.ceiling
    and h.state='settled' and h.charged=0 and fr.charged=0),'charging nothing and releasing the whole hold');
select is((select count(*)::int from ledger.operations
  where kind='settle_usage' and idempotency_key='company-turn-settle:' || :'turn_id'::text),1,'in one settlement');
select is((atum.company_turns_sweep()->>'settled')::int,0,'a second sweep settles nothing');
select is((select count(*)::int from atum_private.company_turn_calls where reservation=:'turn_id'),0,
  'and no paid call was recorded');
update atum_private.device_service_work_t3_mcp
  set expires_at_ms=(extract(epoch from clock_timestamp())*1000)::bigint - 1 where device_service_id=:'mac_owner';
select is(atum.scoped_work_withdrawn_targets(:'owner_id',null,:'off_rev'),'{"targets":[],"unavailable":1}'::jsonb,
  'a launch whose Mac publication expired is counted, not guessed');
select is(pg_temp.fence_stop(:'scoped_grant'),'{"unavailable":true}'::jsonb,'and the agent is told it cannot be reached');
rollback to fence_account;

-- 2. The Mac holder pauses one plan.
savepoint fence_plan;
select atum.device_service_work_consent_revoke(:'owner_id','{"operation":"work_consent_revoke","provider":"claude"}'::jsonb);
select atum.device_service_work_consent_revoke(:'owner_id','{"operation":"work_consent_revoke","provider":"antigravity"}'::jsonb);
select is(pg_temp.fence_grant(:'scoped_grant'),:'untouched','pausing other plans leaves a Codex launch alone');
select is(pg_temp.relay(:'scoped_grant')->>'runId','run-a','which can still be followed');
select atum.device_service_work_consent_revoke(:'owner_id',
  '{"operation":"work_consent_revoke","provider":"codex"}'::jsonb)->>'revision' as plan_rev \gset
select is(pg_temp.fence_grant(:'scoped_grant'),'redeemed|true|work_plan_off:codex:' || :'plan_rev' || '|thread-a|run-a|false',
  'pausing its own plan cancels the launch');
select is(pg_temp.fence_turn(:'turn_id'),:'interrupted','and ends the turn');
select is(atum.scoped_work_withdrawn_targets(:'owner_id','codex',:'plan_rev'),
  jsonb_build_object('targets',jsonb_build_array(:'bound_route'::jsonb),'unavailable',0),'the pause lists the launch');
select is(atum.scoped_work_withdrawn_targets(:'owner_id',null,:'plan_rev'),:'none'::jsonb,'not as an account withdrawal');
select is(atum.scoped_work_withdrawn_targets(:'owner_id','claude',:'plan_rev'),:'none'::jsonb,'nor under another plan');
select is(atum.device_service_work_account_consent_set(:'owner_id',
  '{"operation":"work_account_consent_set","alsoWhenScheduled":false,"resumePlan":"codex"}'::jsonb)->>'state','on',
  'the plan is resumed');
select throws_ok(format('select pg_temp.relay(%L)',:'scoped_grant'),'P0001','matrix_denied',
  'resuming the plan does not revive the launch');
rollback to fence_plan;

savepoint fence_old_pause;
insert into atum_private.work_consents(owner,provider,state,revision,revoked_at)
  select owner,'codex','off',7,granted_at - interval '1 second' from atum_private.work_account_consents
  where owner=:'owner_id';
select is(pg_temp.fence_grant(:'scoped_grant'),:'untouched','a pause older than the account grant is ignored');
update atum_private.work_consents set revision=8,
    revoked_at=(select granted_at from atum_private.work_account_consents where owner=:'owner_id')
  where owner=:'owner_id' and provider='codex';
select is(pg_temp.fence_grant(:'scoped_grant'),:'untouched','so is the row a resume leaves behind');
select is(pg_temp.relay(:'scoped_grant')->>'runId','run-a','and the launch can still be followed');
rollback to fence_old_pause;

-- 3. Withdrawal after the answer, between two chunks of the reply.
savepoint fence_reply;
select is(pg_temp.fence_settle(true),'{"state":"settled","publication":"reply"}'::jsonb,'the turn is answered');
select pg_temp.fence_check(0,2,repeat('1',64)) as first_chunk \gset
select is(:'first_chunk'::jsonb->>'kind','scoped','a reply made on the Mac is marked as such');
select is(:'first_chunk'::jsonb#>>'{receipt,state}','checked','with the usual receipt');
select is(:'first_chunk'::jsonb->'route',:'bound_route'::jsonb,'and its original launch target');
select pg_temp.fence_off(:'owner_id') as reply_rev \gset
select is(pg_temp.fence_turn(:'turn_id'),'settled|cancelled|-|settled|work_withdrawn',
  'withdrawal between chunks withholds the rest of the reply');
select is((select chunk_count::text || ':' || cardinality(chunk_digests) from atum_private.company_turns
  where id=:'turn_id'),'2:1','the recorded chunk is kept');
select is(pg_temp.fence_check(1,2,repeat('2',64)),'{"kind":"blocked","receipt":{"state":"closed"}}'::jsonb,
  'the next chunk is refused');
select is(pg_temp.fence_check(0,2,repeat('1',64)),'{"kind":"blocked","receipt":{"state":"closed"}}'::jsonb,
  'and the first cannot be checked again');
select is(atum.scoped_work_withdrawn_targets(:'owner_id',null,:'reply_rev'),
  jsonb_build_object('targets',jsonb_build_array(:'bound_route'::jsonb),'unavailable',0),
  'a run that already answered is still listed');
select is((select count(*)::int from ledger.operations
  where kind='settle_usage' and idempotency_key='company-turn-settle:' || :'turn_id'::text),1,'the hold was settled once');
rollback to fence_reply;

-- 4. What a reply check calls each kind of turn.
savepoint fence_kinds;
select pg_temp.fence_settle(true);
savepoint kind;
update atum_private.device_service_work_t3_mcp
  set expires_at_ms=(extract(epoch from clock_timestamp())*1000)::bigint - 1 where device_service_id=:'mac_owner';
select is(pg_temp.fence_check(0,1,repeat('1',64)) - 'receipt','{"kind":"blocked"}'::jsonb,
  'a reply whose Mac publication is gone is blocked');
rollback to kind;
update atum_private.company_base_mac_grants set work_thread=null,work_run=null where grant_id=:'scoped_grant';
select is(pg_temp.fence_check(0,1,repeat('1',64)) - 'receipt','{"kind":"blocked"}'::jsonb,
  'a redeemed grant with no bound launch is blocked');
rollback to kind;
update atum_private.company_base_mac_grants set state='revoked',redeemed_at=null,work_thread=null,work_run=null,
    revoked_at=clock_timestamp(),cancel_requested_at=clock_timestamp(),revoke_reason='base_mac_stale_heartbeat'
  where grant_id=:'scoped_grant';
select is(pg_temp.fence_check(0,1,repeat('1',64)) - 'receipt','{"kind":"ordinary"}'::jsonb,
  'a turn that fell back to the wallet before any launch is ordinary');
rollback to kind;
delete from atum_private.company_base_mac_grants where grant_id=:'scoped_grant';
select is(pg_temp.fence_check(0,1,repeat('1',64)),
  jsonb_build_object('kind','ordinary','receipt',:'first_chunk'::jsonb->'receipt'),
  'a turn that never used a Mac is ordinary and keeps the usual receipt');
rollback to fence_kinds;

-- 5. Launched but not yet bound, and minted but not yet redeemed.
savepoint fence_gap;
update atum_private.company_base_mac_grants set work_thread=null,work_run=null where grant_id=:'scoped_grant';
select pg_temp.fence_off(:'owner_id') as gap_rev \gset
select is(pg_temp.fence_grant(:'scoped_grant'),'redeemed|true|work_account_off:' || :'gap_rev' || '|-|-|false',
  'a launch that is not bound yet is cancelled too');
select is(pg_temp.fence_turn(:'turn_id'),:'interrupted','and its turn ends');
select throws_ok(format('select pg_temp.relay(%L,%L,%L)',:'scoped_grant','thread-a','run-a'),'P0001','matrix_denied',
  'the late bind is refused');
select is(atum.scoped_work_withdrawn_targets(:'owner_id',null,:'gap_rev'),:'none'::jsonb,
  'nothing is listed without a bound target');
select throws_ok(format('select pg_temp.fence_stop(%L)',:'scoped_grant'),'P0001','matrix_denied','and no stop is guessed');
rollback to fence_gap;

savepoint fence_issued;
update atum_private.company_base_mac_grants set state='issued',redeemed_at=null,work_thread=null,work_run=null
  where grant_id=:'scoped_grant';
select pg_temp.fence_off(:'owner_id') as issued_rev \gset
select is(pg_temp.fence_grant(:'scoped_grant'),'revoked|true|work_account_off:' || :'issued_rev' || '|-|-|true',
  'a grant waiting for redemption is revoked');
select is(pg_temp.fence_turn(:'turn_id'),:'interrupted','and its turn ends');
select is(atum.company_base_mac_grant_redeem(:'tok_dig_1',:'comp_a',:'agent_a',:'room_inc_a',1,:'mac_owner',
  1,'codex:sol',:'inp_dig_1')->>'error','grant_revoked','it can no longer be redeemed');
select throws_ok(format('select pg_temp.fence_stop(%L)',:'scoped_grant'),'P0001','matrix_denied',
  'and never authorizes a stop');
rollback to fence_issued;

-- 6. The agent stops its own launch.
savepoint fence_stop;
select throws_ok(format('select pg_temp.fence_stop(%L,%L)',:'scoped_grant',repeat('b',64)),'P0001','matrix_denied',
  'another turn cannot stop it');
select throws_ok(format('select pg_temp.fence_stop(%L)',gen_random_uuid()),'P0001','matrix_denied','nor another grant');
select throws_ok(format('select pg_temp.fence_stop(%L,%L,%L)',:'scoped_grant',repeat('a',64),'not-the-runtime'),
  'P0001','runtime_credential_denied','nor another process');
select is(pg_temp.fence_grant(:'scoped_grant'),:'untouched','a refused stop changes nothing');
update atum_private.work_device_liveness set tunnel_state='sleeping' where device_service_id=:'mac_owner';
update atum_private.company_base_mac_grants
  set issued_at=issued_at - interval '121 seconds',redeemed_at=redeemed_at - interval '121 seconds',
      expires_at=expires_at - interval '121 seconds'
  where grant_id=:'scoped_grant';
select is(pg_temp.fence_stop(:'scoped_grant'),:'bound_route'::jsonb,
  'the stop target is the original launch, with no heartbeat and an expired grant');
select is(pg_temp.fence_grant(:'scoped_grant'),'redeemed|true|work_stop_requested|thread-a|run-a|false',
  'the launch is cancelled before the target is returned');
select is(pg_temp.fence_turn(:'turn_id'),:'interrupted','and its turn ends');
select cancel_requested_at as stopped_at from atum_private.company_base_mac_grants where grant_id=:'scoped_grant' \gset
select is(pg_temp.fence_stop(:'scoped_grant'),:'bound_route'::jsonb,'asking again returns the same target');
select is((select cancel_requested_at from atum_private.company_base_mac_grants where grant_id=:'scoped_grant'),
  :'stopped_at'::timestamptz,'and keeps the first cancellation');
rollback to fence_stop;

savepoint fence_stop_unreachable;
update atum_private.device_service_work_t3_mcp set connect_url='https://other.atumplatform.com/mcp'
  where device_service_id=:'mac_owner';
select is(pg_temp.fence_stop(:'scoped_grant'),'{"unavailable":true}'::jsonb,'a Mac on another address cannot be reached');
select is(pg_temp.fence_grant(:'scoped_grant'),'redeemed|true|work_stop_requested|thread-a|run-a|false',
  'but the launch stays cancelled');
rollback to fence_stop_unreachable;

-- 7. A grant revoked directly, one at a time or for the whole company.
savepoint fence_revoke;
select is(atum.company_base_mac_grant_revoke(:'comp_a',:'scoped_grant','operator')->>'cancelledInflightCount','1',
  'one launch is revoked directly');
select is(pg_temp.fence_grant(:'scoped_grant'),'redeemed|true|operator|thread-a|run-a|false','with the given reason');
select is(pg_temp.fence_turn(:'turn_id'),:'interrupted','and its turn ends the same way');
rollback to fence_revoke;
select is(atum.company_base_mac_grant_revoke(:'comp_a')->>'cancelledInflightCount','1','every launch of a company is revoked');
select is(pg_temp.fence_turn(:'turn_id'),:'interrupted','and the turn ends the same way');
rollback to fence_revoke;
update atum_private.company_base_mac_grants set model='claude-sonnet-4',work_thread=null,work_run=null
  where grant_id=:'scoped_grant';
select pg_temp.fence_off(:'owner_id');
select is(pg_temp.fence_grant(:'scoped_grant'),'redeemed|false|-|-|-|false',
  'ordinary Base Mac inference is not relay work and is not withdrawn');
select is(atum.company_base_mac_grant_revoke(:'comp_a')->>'cancelledInflightCount','1','its direct revoke still cancels it');
select is(pg_temp.fence_turn(:'turn_id'),'open|pending|-|-|-','and leaves its turn as before');
rollback to fence_revoke;

-- 8. The base is cleared by hand.
savepoint fence_clear;
select atum.company_base_mac_clear(:'owner_id',:'comp_a',1)->'revocation' as cleared \gset
select is(:'cleared'::jsonb,
  '{"changed":true,"clearedEpoch":1,"newEpoch":2,"revokedGrants":0,"cancelledInflightGrants":1,"cancelledTurns":1}'::jsonb,
  'clearing the base reports its own counts');
select is(pg_temp.fence_grant(:'scoped_grant'),'redeemed|true|manual_clear|thread-a|run-a|false','and its own reason');
select is(pg_temp.fence_turn(:'turn_id'),'closing|cancelled|-|base_mac_manual_clear|base_mac_manual_clear',
  'and cancels the turn as it always did');
select is(atum.scoped_work_cleared_targets(:'comp_a',1),
  jsonb_build_object('targets',jsonb_build_array(:'bound_route'::jsonb),'unavailable',0),
  'the clear lists the original launch on the Mac it just released');
select is(atum.scoped_work_cleared_targets(:'comp_a',2),:'none'::jsonb,'another epoch lists nothing');
select is(atum.scoped_work_cleared_targets(:'held_company',1),:'none'::jsonb,'another company lists nothing');
select is(atum.scoped_work_withdrawn_targets(:'owner_id',null,1),:'none'::jsonb,'a clear is not a consent withdrawal');
select is(pg_temp.fence_stop(:'scoped_grant'),:'bound_route'::jsonb,'the agent can still ask for the same stop target');
savepoint cleared;
update atum_private.company_base_mac_tombstones set environment_id=gen_random_uuid()
  where company_id=:'comp_a' and epoch=1;
select is(atum.scoped_work_cleared_targets(:'comp_a',1),'{"targets":[],"unavailable":1}'::jsonb,
  'a record of a different Mac is never used');
rollback to cleared;
update atum_private.company_base_macs set state='active',epoch=3,credential_ref=:'sealed_cred_1',
    credential_key_version=1,expires_at=clock_timestamp() + interval '1 day',clear_reason=null
  where company_id=:'comp_a';
select is(atum.scoped_work_cleared_targets(:'comp_a',1),'{"targets":[],"unavailable":1}'::jsonb,
  'a later selection, even of the same Mac, is never used');
select is(pg_temp.fence_stop(:'scoped_grant'),'{"unavailable":true}'::jsonb,'for the agent either');
rollback to cleared;
insert into atum_private.company_rollout_holds(subject_kind,subject_id,hold_reason)
  values ('principal',:'owner_id','fence');
select is(atum.scoped_work_cleared_targets(:'comp_a',1),'{"targets":[],"unavailable":1}'::jsonb,
  'a held Mac holder is never contacted');
rollback to cleared;
update atum_private.device_services set state='revoked',revoked_at=clock_timestamp()
  where device_service_id=:'mac_owner';
select is(atum.scoped_work_cleared_targets(:'comp_a',1),'{"targets":[],"unavailable":1}'::jsonb,
  'a revoked Mac is never contacted');
rollback to fence_clear;

savepoint fence_off_then_clear;
select pg_temp.fence_off(:'owner_id') as early_rev \gset
select is((atum.company_base_mac_clear(:'owner_id',:'comp_a',1)->>'ok')::boolean,true,'the base is cleared after a withdrawal');
select is(pg_temp.fence_grant(:'scoped_grant'),'redeemed|true|work_account_off:' || :'early_rev' || '|thread-a|run-a|false',
  'the withdrawal stays the reason');
select is(atum.scoped_work_cleared_targets(:'comp_a',1),:'none'::jsonb,'the clear never lists the earlier withdrawal');
select is(atum.scoped_work_withdrawn_targets(:'owner_id',null,:'early_rev'),
  jsonb_build_object('targets',jsonb_build_array(:'bound_route'::jsonb),'unavailable',0),
  'which still reaches the Mac that was just released');
rollback to fence_off_then_clear;

-- 9. A grant that only ran out of time is left as it was.
savepoint fence_expiry;
update atum_private.company_base_mac_grants
  set issued_at=issued_at - interval '121 seconds',redeemed_at=redeemed_at - interval '121 seconds',
      expires_at=expires_at - interval '121 seconds'
  where grant_id=:'scoped_grant';
select throws_ok(format('select pg_temp.relay(%L)',:'scoped_grant'),'P0001','matrix_denied','an expired grant cannot be followed');
select is(pg_temp.fence_grant(:'scoped_grant'),:'untouched','expiry alone cancels nothing');
select is(pg_temp.fence_turn(:'turn_id'),'open|pending|-|-|-','and leaves the turn open');
select pg_temp.fence_off(:'owner_id') as late_rev \gset
select is(pg_temp.fence_grant(:'scoped_grant'),'redeemed|true|work_account_off:' || :'late_rev' || '|thread-a|run-a|false',
  'a withdrawal still stops a launch whose grant has expired');
rollback to fence_expiry;

-- 10. A turn with no wallet hold, next to one that already ended.
savepoint fence_free;
select pg_temp.fence_settle(false);
select ledger._hold(:'comp_a',500000,'usage','fence-existing-funds',atum_private.company_ledger_accounts(:'comp_a'));
select pg_temp.reserve_base('$fence-free',repeat('d',64),true) as free_turn \gset
select atum.company_base_mac_grant_mint(:'comp_a',:'agent_a',:'room_inc_a',1,
  'codex:sol',:'inp_dig_2',:'tok_dig_2',60,:'free_turn')->>'grantId' as free_grant \gset
select atum.company_base_mac_grant_redeem(:'tok_dig_2',:'comp_a',:'agent_a',:'room_inc_a',1,:'mac_owner',
  1,'codex:sol',:'inp_dig_2');
select is(atum.scoped_work_route('d0-company-runtime',:'room','$fence-free',repeat('d',64),
  :'free_grant','thread-f','run-f')->>'runId','run-f','a second launch is bound on a turn with no hold');
select pg_temp.fence_off(:'owner_id') as free_rev \gset
select is(pg_temp.fence_grant(:'free_grant'),'redeemed|true|work_account_off:' || :'free_rev' || '|thread-f|run-f|false',
  'the running launch is cancelled');
select is(pg_temp.fence_grant(:'scoped_grant'),:'untouched','the launch of a turn that already ended is left alone');
select is(jsonb_path_query_array(atum.scoped_work_withdrawn_targets(:'owner_id',null,:'free_rev'),'$.targets[*].runId'),
  '["run-f"]'::jsonb,'and only the running one is listed');
select is((atum.company_turns_sweep()->>'settled')::int,1,'the sweep settles the turn with no hold');
select ok(exists (select 1 from atum_private.company_turns where id=:'free_turn' and state='settled'
  and disposition='notice' and hold is null and ceiling=0 and charged=0 and released=0),'at zero charged and zero released');
select is((select count(*)::int from ledger.operations
  where idempotency_key='company-turn-settle:' || :'free_turn'::text),0,'with no ledger entry');
select is((select count(*)::int from atum_private.company_turn_calls where reservation in (:'turn_id',:'free_turn')),0,
  'and no paid call on either turn');
rollback to fence_free;

-- 11. Ordinary Base Mac inference next to a Work launch that was never bound.
-- Each grant below is minted and redeemed through the real functions.
create function pg_temp.fence_answer(ev text, digest text) returns text language sql as $$
  select atum.company_turn('d0-company-runtime',pg_temp.fence_room(),ev,null,'settle',
    jsonb_build_object('capabilityDigest',digest,'answered',true))->>'publication'
$$;
-- kind : receipt state : carries a route
create function pg_temp.fence_kind(ev text, digest text) returns text language sql as $$
  select (r->>'kind') || ':' || (r#>>'{receipt,state}') || ':' || (r ? 'route')
  from atum.scoped_work_reply_check('d0-company-runtime',pg_temp.fence_room(),ev,pg_temp.base_src(),
    jsonb_build_object('capabilityDigest',digest,'kind','reply','chunkIndex',0,'chunkCount',1,
      'payloadDigest',repeat('1',64))) r
$$;
create function pg_temp.fence_paid_at(digest text) returns text language plpgsql as $$
declare r jsonb; m text; d text;
begin
  r := atum.company_turn_model_reserve(digest,'fence-paid','nguyet-thuc',10);
  return (r->>'state') || ':' || coalesce(r->>'reason','');
exception when others then
  get stacked diagnostics m = message_text, d = pg_exception_detail;
  return m || ':' || coalesce(d,'');
end $$;

savepoint fence_plain;
select pg_temp.fence_settle(false);
savepoint funded;
select pg_temp.reserve_base('$fence-plain',repeat('d',64)) as plain_turn \gset
select ok((select hold is not null and ceiling > 0 from atum_private.company_turns where id=:'plain_turn'),
  'a new turn is admitted against the company wallet');
savepoint plain;
select atum.company_base_mac_grant_mint(:'comp_a',:'agent_a',:'room_inc_a',1,
  'claude-sonnet-4',:'inp_dig_2',:'tok_dig_2',60,:'plain_turn')->>'grantId' as plain_grant \gset
select is(atum.company_base_mac_grant_redeem(:'tok_dig_2',:'comp_a',:'agent_a',:'room_inc_a',1,:'mac_owner',
  1,'claude-sonnet-4',:'inp_dig_2')->>'ok','true','ordinary Base Mac inference is minted and redeemed');
select throws_ok(format($$select atum.scoped_work_route('d0-company-runtime',%L,'$fence-plain',repeat('d',64),%L,'thread-p','run-p')$$,
  :'room',:'plain_grant'),'P0001','matrix_denied','an ordinary grant can never be bound to a Work run');
select is(pg_temp.fence_paid_at(repeat('d',64)),'matrix_denied:base_mac_turn','the wallet cannot pay for the same turn');
select is(pg_temp.fence_answer('$fence-plain',repeat('d',64)),'reply','the turn is answered');
select is(pg_temp.fence_kind('$fence-plain',repeat('d',64)),'ordinary:checked:false',
  'its reply is ordinary while the Work publication is live');
savepoint answered;
delete from atum_private.device_service_work_t3_mcp where device_service_id=:'mac_owner';
select is(pg_temp.fence_kind('$fence-plain',repeat('d',64)),'ordinary:checked:false',
  'and when there is no Work publication at all');
rollback to answered;
select is(atum.company_base_mac_grant_revoke(:'comp_a',:'plain_grant','operator')->>'cancelledInflightCount','1',
  'the ordinary grant is cancelled');
select is(pg_temp.fence_kind('$fence-plain',repeat('d',64)),'blocked:checked:false',
  'a cancelled grant releases nothing, though the turn itself still checks');
rollback to plain;

select atum.company_base_mac_grant_mint(:'comp_a',:'agent_a',:'room_inc_a',1,
  'claude-sonnet-4',:'inp_dig_2',:'tok_dig_2',60,:'plain_turn')->>'grantId' as plain_grant \gset
select pg_temp.fence_answer('$fence-plain',repeat('d',64));
select is(pg_temp.fence_kind('$fence-plain',repeat('d',64)),'blocked:checked:false',
  'a grant that was never redeemed releases nothing');
rollback to plain;

select atum.company_base_mac_grant_mint(:'comp_a',:'agent_a',:'room_inc_a',1,
  'claude-sonnet-4',:'inp_dig_2',:'tok_dig_2',60,:'plain_turn')->>'grantId' as plain_grant \gset
update atum_private.company_base_mac_grants
  set issued_at=issued_at - interval '121 seconds',expires_at=expires_at - interval '121 seconds'
  where grant_id=:'plain_grant';
select is(atum.company_base_mac_grant_redeem(:'tok_dig_2',:'comp_a',:'agent_a',:'room_inc_a',1,:'mac_owner',
  1,'claude-sonnet-4',:'inp_dig_2')->>'error','grant_expired','a grant redeemed too late expires');
select pg_temp.fence_answer('$fence-plain',repeat('d',64));
select is(pg_temp.fence_kind('$fence-plain',repeat('d',64)),'blocked:checked:false','and releases nothing');
rollback to plain;

select atum.company_base_mac_grant_mint(:'comp_a',:'agent_a',:'room_inc_a',1,
  'codex:sol',:'inp_dig_2',:'tok_dig_2',60,:'plain_turn')->>'grantId' as plain_grant \gset
select is(atum.company_base_mac_grant_redeem(:'tok_dig_2',:'comp_a',:'agent_a',:'room_inc_a',1,:'mac_owner',
  1,'codex:sol',:'inp_dig_2')->>'ok','true','a Work launch is minted and redeemed but never bound');
select is(pg_temp.fence_paid_at(repeat('d',64)),'matrix_denied:base_mac_turn','the wallet cannot pay for that turn either');
select pg_temp.fence_answer('$fence-plain',repeat('d',64));
select is(pg_temp.fence_kind('$fence-plain',repeat('d',64)),'blocked:checked:false',
  'its reply is blocked while the Work publication is live');
delete from atum_private.device_service_work_t3_mcp where device_service_id=:'mac_owner';
select is(pg_temp.fence_kind('$fence-plain',repeat('d',64)),'blocked:checked:false',
  'and is not mistaken for ordinary when the publication is gone');
select is((select count(*)::int from atum_private.company_turn_calls where reservation=:'plain_turn'),0,
  'no paid call was recorded');
rollback to funded;

select ledger._hold(:'comp_a',500000,'usage','fence-plain-funds',atum_private.company_ledger_accounts(:'comp_a'));
select pg_temp.reserve_base('$fence-promoted',repeat('e',64),true) as promoted_turn \gset
select ok((select hold is null and ceiling = 0 from atum_private.company_turns where id=:'promoted_turn'),
  'with an empty wallet the turn is admitted for the Work plan only');
select atum.company_base_mac_grant_mint(:'comp_a',:'agent_a',:'room_inc_a',1,
  'claude-sonnet-4',:'inp_dig_2',:'tok_dig_2',60,:'promoted_turn')->>'grantId' as plain_grant \gset
select is(atum.company_base_mac_grant_redeem(:'tok_dig_2',:'comp_a',:'agent_a',:'room_inc_a',1,:'mac_owner',
  1,'claude-sonnet-4',:'inp_dig_2')->>'ok','true','an ordinary grant is redeemed on it');
select is(pg_temp.fence_paid_at(repeat('e',64)),'denied:budget_exhausted','nothing can be paid for it');
select pg_temp.fence_answer('$fence-promoted',repeat('e',64));
select is(pg_temp.fence_kind('$fence-promoted',repeat('e',64)),'blocked:checked:false',
  'and its reply is never ordinary');
rollback to fence_plain;

-- 12. A repeated plan pause reports a newer revision than the one that stopped the launch.
savepoint fence_replay;
select atum.device_service_work_consent_revoke(:'owner_id',
  '{"operation":"work_consent_revoke","provider":"codex"}'::jsonb)->>'revision' as pause_rev \gset
select atum.device_service_work_account_consent_set(:'owner_id',
  '{"operation":"work_account_consent_set","alsoWhenScheduled":true}'::jsonb)->>'revision' as later_rev \gset
select atum.device_service_work_consent_revoke(:'owner_id',
  '{"operation":"work_consent_revoke","provider":"codex"}'::jsonb)->>'revision' as replay_rev \gset
select ok(:'replay_rev'::bigint = :'later_rev'::bigint and :'replay_rev'::bigint > :'pause_rev'::bigint,
  'the repeated pause reports the later account revision');
select is(pg_temp.fence_grant(:'scoped_grant'),'redeemed|true|work_plan_off:codex:' || :'pause_rev' || '|thread-a|run-a|false',
  'and writes nothing');
select is(atum.scoped_work_withdrawn_targets(:'owner_id','codex',:'replay_rev'),
  jsonb_build_object('targets',jsonb_build_array(:'bound_route'::jsonb),'unavailable',0),
  'the reported revision still lists the launch that pause stopped');
select is(atum.scoped_work_withdrawn_targets(:'owner_id','claude',:'replay_rev'),:'none'::jsonb,'not under another plan');
select is(atum.scoped_work_withdrawn_targets(:'owner_id',null,:'replay_rev'),:'none'::jsonb,'not as an account withdrawal');
select is(atum.scoped_work_withdrawn_targets(:'admin_id','codex',:'replay_rev'),:'none'::jsonb,'not for another person');
select atum.device_service_work_account_consent_set(:'owner_id',
  '{"operation":"work_account_consent_set","alsoWhenScheduled":true,"resumePlan":"codex"}'::jsonb)->>'revision' as resume_rev \gset
select is(atum.scoped_work_withdrawn_targets(:'owner_id','codex',:'resume_rev'),:'none'::jsonb,
  'once the plan is resumed a newer revision lists nothing');
select is(atum.scoped_work_withdrawn_targets(:'owner_id','codex',:'pause_rev'),
  jsonb_build_object('targets',jsonb_build_array(:'bound_route'::jsonb),'unavailable',0),
  'the revision of the pause itself always does');
rollback to fence_replay;

-- 13. The agent asked for a stop first, then the Mac holder withdraws.
savepoint fence_stop_first;
select pg_temp.fence_stop(:'scoped_grant');
select cancel_requested_at as stopped_at, (select window_expires_at from atum_private.company_turns where id=:'turn_id') as notice_until
  from atum_private.company_base_mac_grants where grant_id=:'scoped_grant' \gset
savepoint stopped;
select atum.device_service_work_consent_revoke(:'owner_id','{"operation":"work_consent_revoke","provider":"claude"}'::jsonb);
select is(pg_temp.fence_grant(:'scoped_grant'),'redeemed|true|work_stop_requested|thread-a|run-a|false',
  'pausing another plan leaves the stopped launch alone');
select pg_temp.fence_off(:'owner_id') as stop_rev \gset
select is(pg_temp.fence_grant(:'scoped_grant'),'redeemed|true|work_account_off:' || :'stop_rev' || '|thread-a|run-a|false',
  'a withdrawal takes over a launch the agent had only asked to stop');
select is(atum.scoped_work_withdrawn_targets(:'owner_id',null,:'stop_rev'),
  jsonb_build_object('targets',jsonb_build_array(:'bound_route'::jsonb),'unavailable',0),
  'so the withdrawal lists it and the stop is tried again');
select is((select cancel_requested_at from atum_private.company_base_mac_grants where grant_id=:'scoped_grant'),
  :'stopped_at'::timestamptz,'the first cancellation time is kept');
select is((select window_expires_at from atum_private.company_turns where id=:'turn_id'),:'notice_until'::timestamptz,
  'and the notice is not extended');
select pg_temp.fence_on(:'owner_id');
select isnt(pg_temp.fence_off(:'owner_id'),:'stop_rev'::text,'a later withdrawal has its own revision');
select is(pg_temp.fence_grant(:'scoped_grant'),'redeemed|true|work_account_off:' || :'stop_rev' || '|thread-a|run-a|false',
  'and does not take the launch over again');
rollback to stopped;
select atum.device_service_work_consent_revoke(:'owner_id',
  '{"operation":"work_consent_revoke","provider":"codex"}'::jsonb)->>'revision' as stop_plan_rev \gset
select is(pg_temp.fence_grant(:'scoped_grant'),'redeemed|true|work_plan_off:codex:' || :'stop_plan_rev' || '|thread-a|run-a|false',
  'pausing its own plan takes the stopped launch over too');
rollback to fence_stop_first;

savepoint fence_revoke_first;
select atum.company_base_mac_grant_revoke(:'comp_a',:'scoped_grant','operator');
select pg_temp.fence_off(:'owner_id') as revoked_rev \gset
select is(pg_temp.fence_grant(:'scoped_grant'),'redeemed|true|operator|thread-a|run-a|false',
  'a launch revoked directly keeps that reason');
select is(atum.scoped_work_withdrawn_targets(:'owner_id',null,:'revoked_rev'),:'none'::jsonb,
  'and is not listed by a later withdrawal');
select is(pg_temp.fence_stop(:'scoped_grant'),:'bound_route'::jsonb,'its stop target stays available to the agent');
rollback to fence_revoke_first;

-- 14. More launches than one page, some of them unreachable.
savepoint fence_pages;
insert into atum_private.company_turns(company,agent,room,event,audience,member,proof,thread,generation,computer,
    incarnation,context_epoch,capability_digest,reserve_state,admitted,state,call_deadline,ceiling,policy_revision,
    expires_at,disposition)
  select t.company,t.agent,t.room,'$fence-page-' || n,t.audience,t.member,t.proof,t.thread,t.generation,t.computer,
    t.incarnation,t.context_epoch,lpad(n::text,64,'0'),'reserved',true,'closing',clock_timestamp() + interval '10 minutes',
    0,t.policy_revision,t.expires_at,'pending'
  from atum_private.company_turns t cross join generate_series(1,104) n where t.id=:'turn_id';
insert into atum_private.company_base_mac_grants(token_digest,company_id,agent_id,room_incarnation,process_generation,
    device_service_id,enrollment_id,enrollment_epoch,environment_id,epoch,model,input_digest,turn_id,state,
    issued_at,expires_at,redeemed_at,work_thread,work_run)
  select lpad(substr(t.event,13),64,'0'),g.company_id,g.agent_id,g.room_incarnation,g.process_generation,
    g.device_service_id,g.enrollment_id,g.enrollment_epoch,g.environment_id,g.epoch,g.model,g.input_digest,t.id,'redeemed',
    g.issued_at,g.expires_at,g.redeemed_at,'thread-' || substr(t.event,13),'run-' || substr(t.event,13)
  from atum_private.company_base_mac_grants g
  join atum_private.company_turns t on t.event like '$fence-page-%' where g.grant_id=:'scoped_grant';
select pg_temp.fence_off(:'owner_id') as page_rev \gset
create temp table fence_stopped as
  select grant_id, row_number() over (order by grant_id) as n from atum_private.company_base_mac_grants
  where revoke_reason='work_account_off:' || :'page_rev' and cancel_requested_at is not null;
select is((select count(*)::int from fence_stopped),105,'one withdrawal cancels all 105 launches');
select is((select count(*)::int from atum_private.company_turns where event like '$fence-page-%'
  and disposition='notice' and notice_kind='interrupted'),104,'and ends every one of their turns');
update atum_private.company_base_mac_grants set process_generation=99
  where grant_id in (select grant_id from fence_stopped where n in (1,50,103));
select atum.scoped_work_withdrawn_targets(:'owner_id',null,:'page_rev') as page_one \gset
select is(jsonb_build_object('targets',jsonb_array_length(:'page_one'::jsonb->'targets'),
    'unavailable',:'page_one'::jsonb->'unavailable','next',:'page_one'::jsonb->>'next'),
  jsonb_build_object('targets',98,'unavailable',2,'next',(select grant_id from fence_stopped where n=100)),
  'the first page holds 100 launches: 98 targets, 2 unreachable, and names where to continue');
select atum.scoped_work_withdrawn_targets(:'owner_id',null,:'page_rev',(:'page_one'::jsonb->>'next')::uuid) as page_two \gset
select is(jsonb_build_object('targets',jsonb_array_length(:'page_two'::jsonb->'targets'),
    'unavailable',:'page_two'::jsonb->'unavailable','more',:'page_two'::jsonb ? 'next'),
  '{"targets":4,"unavailable":1,"more":false}'::jsonb,'the second page holds the last 5 and ends the list');
select is((select array_agg((x#>>'{}')::uuid) from jsonb_path_query(
    jsonb_build_array(:'page_one'::jsonb,:'page_two'::jsonb),'$[*].targets[*].grantId') x),
  (select array_agg(grant_id order by grant_id) from fence_stopped where n not in (1,50,103)),
  'together the pages list every reachable launch once, in grant order');
drop table fence_stopped;
rollback to fence_pages;
