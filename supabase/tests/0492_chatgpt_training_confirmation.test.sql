\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir fixtures/0465_hermes_chats.seed.sql
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
    identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
    matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state,created_at,revoked_at)
select id,owner,label,'26.6.2',identity_key,atum_private.key_id(identity_key),approval_key,
  atum_private.key_id(approval_key),'@owner:authority.test',matrix_device,
  'aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,array['terminal'],array['test-controller'],'active',clock_timestamp(),null
from (values
  ('33600000-0000-4000-8000-000000000001'::uuid,current_setting('ch.owner')::uuid,'Relay Mac','RELAY-MAC',decode(repeat('51',91),'hex'),decode(repeat('52',91),'hex')),
  ('33600000-0000-4000-8000-000000000002'::uuid,current_setting('ch.owner')::uuid,'Other Mac','OTHER-MAC',decode(repeat('61',91),'hex'),decode(repeat('62',91),'hex'))
) d(id,owner,label,matrix_device,identity_key,approval_key);

select is(atum.provider_training_confirmation(current_setting('ch.owner')::uuid,'revoke',
 '{"requestId":"49200000-0000-4000-8000-000000000003"}')->>'completed','true','empty revoke short-circuits');
create function pg_temp.confirm_input() returns jsonb language sql as $$
 select jsonb_build_object('wordingVersion','chatgpt-google-v1','transferWordingVersion','chatgpt-google-transfer-v1',
  'connectionId',connection_id) from atum_private.chatgpt_relays where owner=current_setting('ch.owner')::uuid $$;
create function pg_temp.confirm(p_action text,p_input jsonb default '{}'::jsonb) returns jsonb language sql as $$
 select atum.provider_training_confirmation(current_setting('ch.owner')::uuid,p_action,p_input) $$;
create function pg_temp.enable_relay(p_label text default 'Republished model') returns jsonb language sql as $$
 select atum.chatgpt_relay_enable(current_setting('ch.owner')::uuid,jsonb_build_object(
  'profile','atum.chatgpt-relay/1','requestId',gen_random_uuid(),
  'deviceServiceId','33600000-0000-4000-8000-000000000001',
  'models',jsonb_build_array(jsonb_build_object('id','test-model','displayName',p_label,
   'efforts',jsonb_build_array('high'),'defaultEffort','high','contextBudget',10000,'outputBudget',1000))))
$$;
select pg_temp.enable_relay('Initial model');
select is(pg_temp.confirm('read')->>'current','false','absent confirmation fails closed');
select is(pg_temp.confirm('confirm',pg_temp.confirm_input())->>'current','true','explicit owner confirmation becomes current');
select is(pg_temp.confirm('confirm',pg_temp.confirm_input())->>'revision','1','identical confirm does not bump revision');
select is((select count(*)::int from atum_private.provider_training_confirmation_audit where action='confirm'),1,'only changes audited');
select ok((select length(wording_sha256)=64 and length(transfer_wording_sha256)=64 and transfer_confirmed_at is not null
 from atum_private.provider_training_confirmations where owner=current_setting('ch.owner')::uuid),'server hashes and transfer acceptance stored');
select throws_ok($$select pg_temp.confirm('confirm',pg_temp.confirm_input()||'{"wordingVersion":"chatgpt-training-off-v1"}')$$,
 'PT409','training_conflict','stale wording refused');
select throws_ok($$select pg_temp.confirm('confirm',pg_temp.confirm_input()||'{"transferWordingVersion":"old"}')$$,
 'PT409','training_conflict','stale transfer refused');
select throws_ok($$select pg_temp.confirm('confirm',pg_temp.confirm_input()||'{"connectionId":"00000000-0000-4000-8000-000000000001"}')$$,
 'PT409','training_conflict','stale connection refused');
select set_config('ch.connection',(select connection_id::text from atum_private.chatgpt_relays where owner=current_setting('ch.owner')::uuid),true);
select pg_temp.enable_relay();
select is((select connection_id::text from atum_private.chatgpt_relays where owner=current_setting('ch.owner')::uuid),current_setting('ch.connection'),'same-device revision preserves UUID');
select is(pg_temp.confirm('read')->>'current','true','same-device republication preserves confirmation');
select atum.chatgpt_relay_disable(current_setting('ch.owner')::uuid,jsonb_build_object(
 'profile','atum.chatgpt-relay/1','requestId',gen_random_uuid(),'expectedRevision',2));
select pg_temp.enable_relay();
select is(pg_temp.confirm('read')->>'current','false','disconnect then enable invalidates confirmation');
select is(pg_temp.confirm('confirm',pg_temp.confirm_input())->>'revision','2','reconfirmation advances monotonic revision');

insert into atum_private.matrix_chatgpt_model_choices(owner,agent,model,effort)
 values(current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,'test-model','high');

create function pg_temp.admit(p_action text) returns jsonb language sql as $$
 select atum.host_chatgpt_relay('46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',
 repeat('a',64),current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,1,
 '49200000-0000-4000-8000-000000000002',(pg_temp.confirm_input()->>'connectionId')::uuid,4,true,2,p_action) $$;
select is(pg_temp.admit('admit')->>'model','test-model','admission derives trusted model');
select throws_ok($$select pg_temp.admit('admit')$$,'P0001','idempotency_conflict','single-use invocation refuses replay');
select is(pg_temp.admit('check')->>'chatgpt_google_revision','2','fresh confirmation checked on active lease');
update atum_private.chatgpt_relay_admissions set expires_at=clock_timestamp()-interval '1 second';
select throws_ok($$select pg_temp.admit('check')$$,'P0001','subscription_relay_expired','expired lease is an availability outcome');
update atum_private.chatgpt_relay_admissions set expires_at=clock_timestamp()+interval '75 seconds';
update atum_private.provider_training_confirmations set transfer_confirmed_at=null where owner=current_setting('ch.owner')::uuid;
select is(pg_temp.confirm('read')->>'current','false','missing transfer acceptance fails closed');
select throws_ok($$select pg_temp.admit('check')$$,'P0001','subscription_revoked','missing transfer refuses admitted call');
update atum_private.provider_training_confirmations set transfer_confirmed_at=confirmed_at where owner=current_setting('ch.owner')::uuid;
select pg_temp.confirm('revoke','{"requestId":"49200000-0000-4000-8000-000000000001"}');
select is(pg_temp.confirm('read')->>'current','false','revoke fences admission before drain');
select throws_ok($$select pg_temp.admit('complete')$$,'P0001','subscription_revoked','racing revoke fences response completion');
select throws_ok($$select pg_temp.confirm('confirm',pg_temp.confirm_input())$$,'PT409','training_conflict','concurrent confirm blocked');
select throws_ok($$select pg_temp.confirm('finish','{"requestId":"49200000-0000-4000-8000-000000000001"}')$$,
 'P0001','training_drain_pending','finish waits for live relay lease');
select is(pg_temp.confirm('revoke','{"requestId":"49200000-0000-4000-8000-000000000004"}')->>'completed','false','new-key revoke keeps live lease fenced');
select is(pg_temp.confirm('finish','{"requestId":"49200000-0000-4000-8000-000000000004"}')->>'completed','false','new-key finish waits for live lease');
update atum_private.agent_runtime set generation=generation+1,desired='stopped' where agent=current_setting('ch.agent')::uuid;
select lives_ok($$select pg_temp.admit('release')$$,'release authenticates admitting host despite generation change');
select is(pg_temp.confirm('revoke','{"requestId":"49200000-0000-4000-8000-000000000004"}')->>'revision','3','new-key retry completes after release');
select is(pg_temp.confirm('finish','{"requestId":"49200000-0000-4000-8000-000000000004"}')->>'completed','true','adopting key receipt replays');
select is(pg_temp.confirm('confirm',pg_temp.confirm_input())->>'current','true','confirm works after adopted fence completes');
select is(pg_temp.confirm('revoke','{"requestId":"49200000-0000-4000-8000-000000000004"}')->>'revision','3','completed adopting key cannot revoke reconfirmation');
update atum_private.chatgpt_relay_admissions set finished=false,expires_at=clock_timestamp()+interval '75 seconds';
select pg_temp.confirm('revoke','{"requestId":"49200000-0000-4000-8000-000000000005"}');
update atum_private.chatgpt_relay_admissions set expires_at=clock_timestamp()-interval '1 second';
select is(pg_temp.confirm('finish','{"requestId":"49200000-0000-4000-8000-000000000006"}')->>'completed','true','new-key finish completes expired lease fence');
select is(pg_temp.confirm('confirm',pg_temp.confirm_input())->>'current','true','confirm works after expiry drain');
-- Non-current confirmation still receives a durable revoked timestamp on short circuit.
update atum_private.provider_training_confirmations set transfer_confirmed_at=null,revoked_at=null;
select is(pg_temp.confirm('revoke','{"requestId":"49200000-0000-4000-8000-000000000007"}')->>'completed','true','stale confirmation revoke completes immediately');
select ok((select revoked_at is not null from atum_private.provider_training_confirmations where owner=current_setting('ch.owner')::uuid),'short circuit stamps stale confirmation revoked_at');
select is(pg_temp.confirm('revoke','{"requestId":"49200000-0000-4000-8000-000000000001"}')->>'completed','true','revoke replay retained');
update atum_private.chatgpt_relay_admissions set expires_at=clock_timestamp()-interval '6 days';
select atum_private.chatgpt_relay_prune();
select is((select count(*)::int from atum_private.chatgpt_relay_admissions),1,'retry-window tombstone retained');
update atum_private.chatgpt_relay_admissions set expires_at=clock_timestamp()-interval '8 days';
select atum_private.chatgpt_relay_prune();
select is((select count(*)::int from atum_private.chatgpt_relay_admissions),0,'old tombstone pruned');
select ok(not has_table_privilege('service_role','atum_private.provider_training_confirmations','SELECT')
 and not has_table_privilege('authenticated','atum_private.provider_training_confirmations','INSERT'),'private table has no direct client access');
set local role authenticated;
select throws_ok($$select pg_temp.confirm('read')$$,'42501',null,'authenticated cannot call service RPC');
reset role;
select throws_ok($$select atum_private.operator_erase_account_provider_location_state(current_setting('ch.owner')::uuid)$$,
 'P0001','matrix_denied','active owner cannot be erased');
update atum.principals set state='suspended' where id=current_setting('ch.owner')::uuid;
select atum_private.operator_erase_account_provider_location_state(current_setting('ch.owner')::uuid);
select is((select count(*)::int from atum_private.provider_training_confirmations where owner=current_setting('ch.owner')::uuid),0,'account erasure deletes confirmation');
select is((select count(*)::int from atum_private.provider_training_confirmation_audit where owner=current_setting('ch.owner')::uuid),0,'account erasure deletes audit/receipts');
select ok(position('pg_advisory_xact_lock_shared' in pg_get_functiondef('atum.host_chatgpt_relay(uuid,uuid,text,uuid,uuid,bigint,uuid,uuid,bigint,boolean,bigint,text)'::regprocedure))>0,'relay takes shared owner fence');
select * from finish();
rollback;
