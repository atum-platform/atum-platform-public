-- Exercise the same enrolled Mac, room and admitted turn with the ordinary
-- Work publication, subscription, consent and heartbeat. Leave the original
-- grant lifecycle fixture unchanged for the rest of this transaction.
savepoint scoped_work_fixture;
select ok(not has_function_privilege('authenticated',
  'atum.scoped_work_route(text,text,text,text,uuid,text,text)','EXECUTE'), 'no user access to relay credentials');
select ok(not has_function_privilege('anon',
  'atum.scoped_work_route(text,text,text,text,uuid,text,text)','EXECUTE'), 'no anonymous relay credentials');

create function pg_temp.relay(g uuid default null, th text default null, r text default null)
returns jsonb language sql as $$
  select atum.scoped_work_route('d0-company-runtime',
    (select room from atum_private.company_turns where event='$base1'),'$base1',repeat('a',64),g,th,r)
$$;
select is(pg_temp.relay(),'{"route":"wallet"}'::jsonb,'no route from a base designation alone');
select throws_ok(format('select atum.scoped_work_route(%L,%L,%L,%L)',
  'd0-company-runtime',:'room','$base1',repeat('b',64)),'P0001','matrix_denied','cannot borrow another turn');
insert into atum_private.device_service_work_t3_mcp(device_service_id,connect_url,sealed_credential,key_version,expires_at_ms)
  values (:'mac_owner','https://base1.atumplatform.com/mcp',:'sealed_cred_1',1,
          (extract(epoch from clock_timestamp())*1000)::bigint + 600000);
insert into atum_private.work_subscription_facts(device_service_id,provider,state,observed_ms,models)
  values (:'mac_owner','codex','connected',(extract(epoch from clock_timestamp())*1000)::bigint,
          '[{"id":"sol","displayName":"Sol"}]'::jsonb);
select atum.device_service_work_heartbeat(:'owner_id',jsonb_build_object('operation','work_heartbeat',
  'deviceServiceId',:'mac_owner','accountId',:'owner_id','routeEpoch',1,'tunnelState','online'));
select is(pg_temp.relay(),'{"route":"wallet"}'::jsonb,'a publication cannot grant consent');
insert into atum_private.work_account_consents(owner,state,revision,granted_at)
  values (:'owner_id','on',1,clock_timestamp());
select is(pg_temp.relay()#>>'{server,deviceServiceId}',:'mac_owner','the base uses the same consented Work Mac');
select is(pg_temp.relay()->>'turnId',:'turn_id','turn identifier comes from the checked reservation');
update atum_private.work_device_liveness set tunnel_state='sleeping' where device_service_id=:'mac_owner';
select is(pg_temp.relay(),'{"route":"wallet"}'::jsonb,'asleep before dispatch can use company funding');
update atum_private.work_device_liveness set tunnel_state='online' where device_service_id=:'mac_owner';
update atum_private.device_service_work_t3_mcp set connect_url='https://other.atumplatform.com/mcp' where device_service_id=:'mac_owner';
select is(pg_temp.relay(),'{"route":"wallet"}'::jsonb,'a different tunnel cannot inherit the delegation');
update atum_private.device_service_work_t3_mcp set connect_url='https://base1.atumplatform.com/mcp' where device_service_id=:'mac_owner';

select is((atum.company_base_mac_status(:'owner_id',:'comp_a')#>>'{status,ready}')::boolean,
  true,'active consent and a live personal publication make the selected Mac ready');

select is(atum_private.scoped_work_dm_ready(:'comp_a',:'owner_id'),true,
  'the Mac holder can use the same plan in their own DM');
select is(atum_private.scoped_work_dm_ready(:'comp_a',:'admin_id'),false,
  'an active shared-channel Mac does not mark another member DM as ready');

savepoint work_only;
select atum.company_turn('d0-company-runtime',:'room','$base1',null,'settle',
  jsonb_build_object('capabilityDigest',repeat('a',64),'answered',false));
select ledger._hold(:'comp_a',500000,'usage','reserve-existing-funds',atum_private.company_ledger_accounts(:'comp_a'));
select pg_temp.reserve_base('$no-wallet',repeat('b',64),true);
select reserve_state, id as prepaid_turn from atum_private.company_turns where event='$no-wallet' \gset
select ok(exists (select 1 from atum_private.company_turns where id=:'prepaid_turn'
  and state='open' and admitted and hold is null and funding_reservation is null and ceiling=0),
  'empty wallet can use the selected Work plan without a hold');
select is(atum.company_turn_model_reserve(repeat('b',64),'never-paid','nguyet-thuc',1)->>'state','denied',
  'zero ceiling prevents a paid request even before dispatch');
select is(atum.scoped_work_route('d0-company-runtime',:'room','$no-wallet',repeat('b',64))->>'route',
  'work','the same scoped broker handles a turn with no wallet');
select is(atum.company_turn('d0-company-runtime',:'room','$no-wallet',null,'settle',
  jsonb_build_object('capabilityDigest',repeat('b',64),'answered',true))->>'state','settled',
  'finish without a ledger hold');
select ok(exists (select 1 from atum_private.company_turns where id=:'prepaid_turn'
  and state='settled' and charged=0 and released=0 and hold is null),'settlement never creates money');

-- One shared agent, two simultaneous private conversations, no wallet.
-- Exercise the same multi-room admission and reader grants as a real DM.
savepoint scoped_dm;
update atum_private.company_agent_room_manifests set admitted_at=clock_timestamp() where agent=:'agent_a';
create function pg_temp.scoped_dm(p_user uuid, p_room text) returns void language plpgsql as $$
declare
  c uuid := current_setting('d0.company')::uuid;
  req uuid := gen_random_uuid();
  claim jsonb;
  proof jsonb;
  k uuid;
  attempt uuid;
begin
  perform atum.company_private_cos_ensure(p_user,c,jsonb_build_object(
    'schemaVersion',1,'requestId',req,'action','ensure','trigger','dm_open'));
  claim := atum.company_agent_room_claim_pending(c,p_user,req);
  k := (claim->>'roomKey')::uuid;
  attempt := (claim->>'attemptId')::uuid;
  proof := jsonb_build_object('roomVersion','11','roomType','io.atum.assistant',
    'encrypted',false,'tombstoned',false,'marker',claim->'marker','powerLevels',claim->'powerLevels');
  perform atum.company_agent_room_bind_pending(k,attempt,p_room,proof ||
    jsonb_build_object('creatorUserId','@d0manager:company-host.invalid'));
  perform atum.company_agent_room_complete_open(k,attempt,p_room,proof || jsonb_build_object(
    'botJoined',true,'memberJoined',true,'pendingInvitesCount',0,'joinedCount',2,'managerLeft',true,
    'joinRule','invite','historyVisibility','joined','guestAccess','forbidden',
    'joinedUserIds',jsonb_build_array(claim#>'{participants,0,userId}',claim#>'{participants,1,userId}')));
end $$;
select pg_temp.scoped_dm(:'owner_id','!scoped-owner:company-host.invalid');
select pg_temp.scoped_dm(current_setting('d0.member')::uuid,'!scoped-member:company-host.invalid');
select atum.company_s2_health_report('d0-company-runtime',jsonb_build_object(
  'schemaVersion',2,'complete',true,'healthy',true,'pluginRevision','s3-plugin','imageLabel',true,
  'joinedRooms',jsonb_build_array(:'room'::text,'!scoped-owner:company-host.invalid','!scoped-member:company-host.invalid'),
  'pendingInvites','[]'::jsonb,'containerStartedAt',clock_timestamp()-interval '1 minute'));
create function pg_temp.reserve_dm(p_room text, p_event text, p_digest text) returns text language sql as $$
  select atum.scoped_work_reserve('d0-company-runtime',p_room,p_event,jsonb_build_object(
    'memberPrincipal',r.member,'readersProved',true,'originServerTs',(extract(epoch from clock_timestamp())*1000)::bigint,
    'roomKey',r.id,'roomRevision',r.room_revision,'contextEpoch',r.context_epoch,'membershipEpoch',r.admission_epoch),
    jsonb_build_object('capabilityDigest',p_digest))->>'state'
  from atum_private.company_agent_rooms r where r.room_id=p_room and r.status='open' and r.kind='dm'
$$;
select is(pg_temp.reserve_dm('!scoped-owner:company-host.invalid','$scoped-owner',repeat('e',64)),
  'reserved','the shared agent can use the selected plan in the custodian DM without funds');
select is(atum.scoped_work_route('d0-company-runtime','!scoped-owner:company-host.invalid',
  '$scoped-owner',repeat('e',64))->>'route','work','the custodian DM resolves to Work');
select is(pg_temp.reserve_dm('!scoped-member:company-host.invalid','$scoped-member',repeat('f',64)),
  'insufficient_funds','the same agent cannot borrow the custodian plan for another member DM');
select throws_ok($$select atum.scoped_work_route('d0-company-runtime','!scoped-member:company-host.invalid',
  '$scoped-member',repeat('e',64))$$,'P0001','matrix_denied','a DM cannot borrow the other room capability');
rollback to scoped_dm;

update atum_private.work_device_liveness set tunnel_state='sleeping' where device_service_id=:'mac_owner';
select pg_temp.reserve_base('$sleeping',repeat('c',64),true);
select is((select reserve_state from atum_private.company_turns where event='$sleeping'),
  'insufficient_funds','an offline Mac and an empty wallet retain the ordinary notice');
update atum_private.work_device_liveness set tunnel_state='online' where device_service_id=:'mac_owner';
select is(pg_temp.reserve_base('$sleeping',repeat('c',64),true),null::uuid,'coming online does not revive a refused turn');
rollback to work_only;
select atum.company_base_mac_grant_mint(:'comp_a',:'agent_a',:'room_inc_a',1,
  'codex:sol',:'inp_dig_1',:'tok_dig_1',60,:'turn_id')->>'grantId' as scoped_grant \gset
select throws_ok('select pg_temp.relay()','P0001','matrix_denied','claimed turn cannot restart selection');
select throws_ok(format('select pg_temp.relay(%L)',:'scoped_grant'),'P0001','matrix_denied','requires online redemption');
select atum.company_base_mac_grant_redeem(:'tok_dig_1',:'comp_a',:'agent_a',:'room_inc_a',1,:'mac_owner',
  1,'codex:sol',:'inp_dig_1');
select is(pg_temp.relay(:'scoped_grant','thread-a','run-a')->>'threadId','thread-a','bind exactly one launch receipt');
select is(pg_temp.relay(:'scoped_grant')->>'runId','run-a','wait and read target the bound run');
select throws_ok(format('select pg_temp.relay(%L,%L,%L)',:'scoped_grant','thread-b','run-b'),
  'P0001','matrix_denied','cannot rebind a grant');
-- Withdrawal after launch is covered where 0687 is installed. An older replay skips it.
select to_regprocedure('atum.scoped_work_stop_route(text,text,text,text,uuid)') is not null as scoped_fence \gset
\if :scoped_fence
\ir 0687_scoped_work_withdrawal.sql
\endif
update atum_private.work_account_consents set state='off',revoked_at=clock_timestamp() where owner=:'owner_id';
select throws_ok(format('select pg_temp.relay(%L)',:'scoped_grant'),'P0001','matrix_denied','revocation withholds the reply');
rollback to scoped_work_fixture;
