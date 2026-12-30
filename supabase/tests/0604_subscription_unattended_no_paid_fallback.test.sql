-- 0604: unattended subscription invocations never fall back to paid managed billing.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql

create function pg_temp.err_detail(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text; v_detail text;
begin
  execute p_sql;
  return 'no error';
exception when others then
  get stacked diagnostics v_state = RETURNED_SQLSTATE, v_msg = MESSAGE_TEXT, v_detail = PG_EXCEPTION_DETAIL;
  return v_state||'/'||v_msg||'/'||coalesce(v_detail,'');
end $$;

select set_config('r.digest',(select policy_digest from atum_private.matrix_model_policy where singleton),true);

select ok(
  not has_function_privilege('public','atum_private.cloud_invocation_unattended(uuid,uuid)','EXECUTE')
  and not has_function_privilege('service_role','atum_private.cloud_invocation_unattended(uuid,uuid)','EXECUTE')
  and not has_function_privilege('public','atum_private.matrix_model_apply_grant(jsonb,uuid)','EXECUTE')
  and has_function_privilege('service_role','atum.cloud_controller_model_fallback(uuid,text,uuid,jsonb)','EXECUTE')
  and not has_function_privilege('public','atum.cloud_controller_model_fallback(uuid,text,uuid,jsonb)','EXECUTE')
  and not has_function_privilege('authenticated','atum.cloud_controller_model_fallback(uuid,text,uuid,jsonb)','EXECUTE'),
  '0604 keeps internal unattended helpers private and fallback on service_role only');

insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
    identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
    matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state,created_at,revoked_at)
values(
  '60400000-0000-4000-8000-000000000001'::uuid,current_setting('f.owner')::uuid,'Relay Mac','26.6.2',
  decode(repeat('51',91),'hex'),atum_private.key_id(decode(repeat('51',91),'hex')),
  decode(repeat('52',91),'hex'),atum_private.key_id(decode(repeat('52',91),'hex')),
  '@owner:authority.test','RELAY-MAC','aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',
  1,array['terminal'],array['test-controller'],'active',clock_timestamp(),null
);

set local role service_role;
select atum.provider_connection_connect(current_setting('f.owner')::uuid,
  jsonb_build_object('profile','atum.provider-connections/1','requestId','60400000-0000-4000-8000-000000000009',
    'provider','opencode_go','secretCiphertext','v1.'||repeat('A',16)||'.'||repeat('B',22)||'.'||repeat('C',40),'keyVersion',1));
reset role;
select set_config('f.og_model',(select model from atum_private.provider_connection_models
  where provider='opencode_go' and active order by model limit 1),true);
select set_config('f.og_effort',(select case when efforts='[]'::jsonb then 'medium' else efforts->>0 end
  from atum_private.provider_connection_models where provider='opencode_go' and model=current_setting('f.og_model')),true);
set local role service_role;
select atum.matrix_model_destination_write(current_setting('f.owner')::uuid,
  current_setting('f.agent')::uuid,jsonb_build_object('profile','atum.model-choice/1.5',
    'requestId','60400000-0000-4000-8000-000000000010','expectedRevision',0,
    'policyDigest',current_setting('r.digest'),'choice',jsonb_build_object('destination','cloud',
      'source','opencode_go','model',current_setting('f.og_model'),'effort',current_setting('f.og_effort'))));
select atum.chatgpt_relay_enable(current_setting('f.owner')::uuid,
  jsonb_build_object('profile','atum.chatgpt-relay/1','requestId','60400000-0000-4000-8000-000000000011',
    'deviceServiceId','60400000-0000-4000-8000-000000000001','models',jsonb_build_array(
      jsonb_build_object('id','gpt-5.6-luna','displayName','GPT-5.6 Luna','efforts','["low","medium","high"]'::jsonb,
        'defaultEffort','medium','contextBudget',196608,'outputBudget',16384))));
reset role;

create function pg_temp.fallback_call(p_reason text default 'subscription_refused') returns jsonb
language sql as $$
  select atum.cloud_controller_model_fallback('16100000-0000-4000-8000-000000000001',repeat('c',64),
    current_setting('f.executor')::uuid,jsonb_build_object('executorId',current_setting('f.executor'),
      'leaseToken',(select r->>'leaseToken' from fl),'invocationId',current_setting('f.invocation'),
      'token',(select cloud_controller_operation#>>'{grants,model,token}' from fd),'reason',p_reason))
$$;

-- 1. Unattended opencode_go (executable on S1 production broker): healthy keeps subscription, revoked refuses without fallback, /model-fallback refused.
insert into atum_private.cloud_occurrences(id,owner,agent,executor,schedule_id,occurrence_at_ms,definition_digest,
  catchup_window_ms,room,state,lease_token,expires_at)
select g.invocation,g.owner,g.agent,g.executor,'unattended-occ',floor(extract(epoch from clock_timestamp())*1000),repeat('a',64),
  120000,'!files:test','claimed',g.lease_token,g.expires_at from atum_private.cloud_model_grants g where invocation=current_setting('f.invocation')::uuid;

select is(atum_private.matrix_model_apply_grant((select cloud_controller_operation from fd),current_setting('f.invocation')::uuid)#>>'{grants,model,source}',
  'opencode_go','healthy occurrence receives opencode_go subscription grant');
select is((select model_max_turn_micro_protons from atum_private.cloud_model_grants where invocation=current_setting('f.invocation')::uuid),
  0::bigint,'occurrence opencode_go grant retains zero Proton cap');
select is(pg_temp.err_detail($$select pg_temp.fallback_call()$$),
  'P0001/matrix_denied/unattended_no_fallback','occurrence refuses /model-fallback exchange');

savepoint og_revoked;
update atum_private.provider_connections set state='revoked',secret_ciphertext=null,key_version=null,
  connected_at=null,revoked_at=clock_timestamp()
  where owner=current_setting('f.owner')::uuid and provider='opencode_go';
select is(pg_temp.err_detail($$select atum_private.matrix_model_apply_grant((select cloud_controller_operation from fd),current_setting('f.invocation')::uuid)$$),
  'P0001/matrix_denied/provider_unavailable','revoked opencode_go occurrence refuses instead of managed fallback');
rollback to savepoint og_revoked;
delete from atum_private.cloud_occurrences where id=current_setting('f.invocation')::uuid;

-- 2. Scheduled queue items (origin_kind='schedule') on opencode_go: same zero-fallback guarantee.
insert into atum_private.cloud_agent_queue(
  owner_principal,agent_principal,source,room_id,event_id,request_hash,origin_kind,sender_device,state
) values (
  current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,'matrix','!files:test','$files',repeat('a',64),'schedule','OWNER','queued'
);
select is(atum_private.matrix_model_apply_grant((select cloud_controller_operation from fd),current_setting('f.invocation')::uuid)#>>'{grants,model,source}',
  'opencode_go','healthy schedule queue item receives opencode_go subscription grant');
select is(pg_temp.err_detail($$select pg_temp.fallback_call()$$),
  'P0001/matrix_denied/unattended_no_fallback','schedule queue item refuses /model-fallback exchange');
savepoint og_revoked;
update atum_private.provider_connections set state='revoked',secret_ciphertext=null,key_version=null,
  connected_at=null,revoked_at=clock_timestamp()
  where owner=current_setting('f.owner')::uuid and provider='opencode_go';
select is(pg_temp.err_detail($$select atum_private.matrix_model_apply_grant((select cloud_controller_operation from fd),current_setting('f.invocation')::uuid)$$),
  'P0001/matrix_denied/provider_unavailable','revoked opencode_go schedule queue item refuses instead of managed fallback');
rollback to savepoint og_revoked;
delete from atum_private.cloud_agent_queue where agent_principal=current_setting('f.agent')::uuid and room_id='!files:test' and event_id='$files';

-- 3. Internal agent-task rooms (sender_device like 'agent:%') on opencode_go: zero-fallback guarantee.
update atum.matrix_invocations set sender_device='agent:22222222-2222-4222-8222-222222222222'
  where fence=current_setting('f.invocation')::uuid;
select is(atum_private.matrix_model_apply_grant((select cloud_controller_operation from fd),current_setting('f.invocation')::uuid)#>>'{grants,model,source}',
  'opencode_go','healthy internal agent task receives opencode_go subscription grant');
select is(pg_temp.err_detail($$select pg_temp.fallback_call()$$),
  'P0001/matrix_denied/unattended_no_fallback','internal agent task refuses /model-fallback exchange');
savepoint og_revoked;
update atum_private.provider_connections set state='revoked',secret_ciphertext=null,key_version=null,
  connected_at=null,revoked_at=clock_timestamp()
  where owner=current_setting('f.owner')::uuid and provider='opencode_go';
select is(pg_temp.err_detail($$select atum_private.matrix_model_apply_grant((select cloud_controller_operation from fd),current_setting('f.invocation')::uuid)$$),
  'P0001/matrix_denied/provider_unavailable','revoked opencode_go internal agent task refuses instead of managed fallback');
rollback to savepoint og_revoked;

-- 4. Unattended chatgpt_plan on S1 (no production chatgptRelay upstream): even healthy relay refuses before commit.
set local role service_role;
select atum.matrix_model_destination_write(current_setting('f.owner')::uuid,
  current_setting('f.agent')::uuid,jsonb_build_object('profile','atum.model-choice/1.5',
    'requestId','60400000-0000-4000-8000-000000000020','expectedRevision',1,
    'policyDigest',current_setting('r.digest'),'choice',jsonb_build_object('destination','cloud',
      'source','chatgpt_plan','model','gpt-5.6-luna','effort','medium')));
reset role;

select is(pg_temp.err_detail($$select atum_private.matrix_model_apply_grant((select cloud_controller_operation from fd),current_setting('f.invocation')::uuid)$$),
  'P0001/matrix_denied/provider_unavailable','unattended chatgpt_plan internal agent task refuses before commit even with healthy relay');

update atum.matrix_invocations set sender_device='OWNER' where fence=current_setting('f.invocation')::uuid;
insert into atum_private.cloud_agent_queue(
  owner_principal,agent_principal,source,room_id,event_id,request_hash,origin_kind,sender_device,state
) values (
  current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,'matrix','!files:test','$files',repeat('a',64),'schedule','OWNER','queued'
);
select is(pg_temp.err_detail($$select atum_private.matrix_model_apply_grant((select cloud_controller_operation from fd),current_setting('f.invocation')::uuid)$$),
  'P0001/matrix_denied/provider_unavailable','unattended chatgpt_plan schedule queue item refuses before commit even with healthy relay');
delete from atum_private.cloud_agent_queue where agent_principal=current_setting('f.agent')::uuid and room_id='!files:test' and event_id='$files';

insert into atum_private.cloud_occurrences(id,owner,agent,executor,schedule_id,occurrence_at_ms,definition_digest,
  catchup_window_ms,room,state,lease_token,expires_at)
select g.invocation,g.owner,g.agent,g.executor,'unattended-chatgpt-occ',floor(extract(epoch from clock_timestamp())*1000),repeat('a',64),
  120000,'!files:test','claimed',g.lease_token,g.expires_at from atum_private.cloud_model_grants g where invocation=current_setting('f.invocation')::uuid;
select is(pg_temp.err_detail($$select atum_private.matrix_model_apply_grant((select cloud_controller_operation from fd),current_setting('f.invocation')::uuid)$$),
  'P0001/matrix_denied/provider_unavailable','unattended chatgpt_plan occurrence refuses before commit even with healthy relay');
delete from atum_private.cloud_occurrences where id=current_setting('f.invocation')::uuid;

-- 5. Interactive DM (non-agent senderDevice, non-schedule, non-occurrence): preserves additive managed fallback.
update atum_private.chatgpt_relays set state='disabled',device_service_id=null,selected_at=null,disabled_at=clock_timestamp()
  where owner=current_setting('f.owner')::uuid;
select ok(atum_private.matrix_model_apply_grant((select cloud_controller_operation from fd),current_setting('f.invocation')::uuid)#>>'{grants,model,source}' is null,
  'interactive DM still admits managed fallback when subscription is unavailable');
select is((select subscription_fallback_reason from atum.cloud_admission_reservations where id=(select reservation from atum_private.cloud_model_grants where invocation=current_setting('f.invocation')::uuid)),
  'subscription_unavailable','interactive unavailable fallback records reason');

-- 6. Signed Mac occurrences (atum.matrix_agent_job_occurrence): refuse unexecutable subscription grants cleanly before commit, allow managed Atum.
select ok(
  has_function_privilege('service_role','atum.matrix_agent_job_occurrence(uuid,uuid,jsonb,text,boolean)','EXECUTE')
  and not has_function_privilege('public','atum.matrix_agent_job_occurrence(uuid,uuid,jsonb,text,boolean)','EXECUTE')
  and not has_function_privilege('anon','atum.matrix_agent_job_occurrence(uuid,uuid,jsonb,text,boolean)','EXECUTE')
  and not has_function_privilege('authenticated','atum.matrix_agent_job_occurrence(uuid,uuid,jsonb,text,boolean)','EXECUTE')
  and not has_function_privilege('ledger_service','atum.matrix_agent_job_occurrence(uuid,uuid,jsonb,text,boolean)','EXECUTE')
  and not has_function_privilege('atum_drive_ingress','atum.matrix_agent_job_occurrence(uuid,uuid,jsonb,text,boolean)','EXECUTE'),
  '0604 preserves signed Mac occurrence execute privileges on service_role only');

select set_config('m.owner',atum.matrix_resolve_principal('https://mac604.test/','MAC604OWNER')->>'principal',true);
select set_config('m.agent',atum.matrix_assign_agent(current_setting('m.owner')::uuid,'https://mac604.test/','mac604-agent','@mac604:mac604.test')::text,true);
select atum.matrix_human_user_record(current_setting('m.owner')::uuid,'https://mac604.test/','MAC604OWNER','@owner:mac604.test');
select set_config('m.executor','60410000-0000-4000-8000-000000000001',true);
select set_config('m.device','60410000-0000-4000-8000-000000000002',true);
select set_config('m.begin',atum.matrix_local_executor_begin(current_setting('m.owner')::uuid,
  current_setting('m.executor')::uuid,'enroll',current_setting('m.agent')::uuid,'MAC-604')::text,true);
select atum.matrix_executor_finish(current_setting('m.owner')::uuid,current_setting('m.executor')::uuid,
  (current_setting('m.begin')::jsonb->>'operationId')::uuid,'Mac604',clock_timestamp()+interval '1 hour');
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
    identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
    matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state,created_at,revoked_at)
values(
  current_setting('m.device')::uuid,current_setting('m.owner')::uuid,'Mac 604','26.6.2',
  decode(repeat('61',91),'hex'),atum_private.key_id(decode(repeat('61',91),'hex')),
  decode(repeat('62',91),'hex'),atum_private.key_id(decode(repeat('62',91),'hex')),
  '@owner:mac604.test',current_setting('m.begin')::jsonb->>'deviceId','aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',
  1,array['terminal'],array['test-controller'],'active',clock_timestamp(),null
);
select atum.matrix_executor_lease(current_setting('m.owner')::uuid,
  jsonb_build_object('operation','acquire','executorId',current_setting('m.executor'),'protocol',2));
select set_config('m.home',atum.matrix_agent_home_read(current_setting('m.owner')::uuid,current_setting('m.agent')::uuid)->>'homeId',true);
select set_config('m.assistant',(select id::text from atum.assistants where principal=current_setting('m.agent')::uuid),true);
select set_config('m.signer',(select identity_key_id from atum_private.device_services where device_service_id=current_setting('m.device')::uuid),true);
select ledger.grant_promo(current_setting('m.owner')::uuid,1000000000000,'test-wallet','test-wallet:mac604');
select atum.cloud_trial_decide(current_setting('m.owner')::uuid,gen_random_uuid(),'accept',161,1);

select set_config('m.fence',(
  select jsonb_build_object('ownerUserId','@owner:mac604.test',
    'agentPrincipal',current_setting('m.agent'),'homeId',current_setting('m.home'),
    'homeEpoch',p.home_epoch,'executorTerm',g.generation,'leaseId',l.token,
    'leaseExpiresAtPlatform',floor(extract(epoch from l.expires_at)*1000)::bigint)::text
  from atum_private.agent_home_placements p
  join atum_private.matrix_executor_leases l on l.agent=p.agent_principal
  join atum_private.cloud_lease_generations g on g.agent=p.agent_principal
  where p.home_id=current_setting('m.home')::uuid
),true);
select set_config('m.lease_id',current_setting('m.fence')::jsonb->>'leaseId',true);
select set_config('m.now_ms',floor(extract(epoch from clock_timestamp())*1000)::bigint::text,true);

create function pg_temp.mac_occ(p_req jsonb) returns jsonb language sql as $$
  select atum.matrix_agent_job_occurrence(current_setting('m.owner')::uuid,current_setting('m.assistant')::uuid,
    jsonb_build_object('meta',jsonb_build_object('signer','mac_executor','signerKeyId',current_setting('m.signer'),
      'deviceServiceId',current_setting('m.device')),'home',current_setting('m.fence')::jsonb,'request',p_req),
    current_setting('m.signer'),true)
$$;

set local role service_role;
select atum.chatgpt_relay_enable(current_setting('m.owner')::uuid,
  jsonb_build_object('profile','atum.chatgpt-relay/1','requestId','60410000-0000-4000-8000-000000000011',
    'deviceServiceId',current_setting('m.device'),'models',jsonb_build_array(
      jsonb_build_object('id','gpt-5.6-luna','displayName','GPT-5.6 Luna','efforts','["low","medium","high"]'::jsonb,
        'defaultEffort','medium','contextBudget',196608,'outputBudget',16384))));
select atum.matrix_model_destination_write(current_setting('m.owner')::uuid,
  current_setting('m.agent')::uuid,jsonb_build_object('profile','atum.model-choice/1.5',
    'requestId','60410000-0000-4000-8000-000000000020','expectedRevision',0,
    'policyDigest',current_setting('r.digest'),'choice',jsonb_build_object('destination','cloud',
      'source','chatgpt_plan','model','gpt-5.6-luna','effort','medium')));
select set_config('m.occ1',pg_temp.mac_occ(jsonb_build_object('operation','claim','executorId',current_setting('m.executor'),
  'protocol',3,'leaseToken',current_setting('m.lease_id'),'scheduleId','mac-occ-1',
  'occurrenceAt',current_setting('m.now_ms')::bigint,'definitionDigest',repeat('a',64),
  'catchupWindowMs',7200000,'roomId','!mac604:test'))->>'occurrenceId',true);
select set_config('m.mac_chatgpt_err',pg_temp.err_detail($$select pg_temp.mac_occ(jsonb_build_object('operation','dispatch',
  'executorId',current_setting('m.executor'),'protocol',3,'leaseToken',current_setting('m.lease_id'),
  'occurrenceId',current_setting('m.occ1')))$$),true);
reset role;

select is(current_setting('m.mac_chatgpt_err'),
  'P0001/matrix_denied/provider_unavailable','signed Mac chatgpt_plan dispatch refuses before commit');
select is((select state from atum_private.cloud_occurrences where id=current_setting('m.occ1')::uuid),
  'claimed','refused signed Mac chatgpt_plan dispatch leaves occurrence claimed');
select is((select count(*)::int from atum_private.cloud_model_grants where invocation=current_setting('m.occ1')::uuid),
  0,'refused signed Mac chatgpt_plan dispatch creates no model grant');

set local role service_role;
select atum.provider_connection_connect(current_setting('m.owner')::uuid,
  jsonb_build_object('profile','atum.provider-connections/1','requestId','60410000-0000-4000-8000-000000000031',
    'provider','opencode_go','secretCiphertext','v1.'||repeat('A',16)||'.'||repeat('B',22)||'.'||repeat('C',40),'keyVersion',1));
reset role;
select set_config('m.og_model',(select model from atum_private.provider_connection_models
  where provider='opencode_go' and active order by model limit 1),true);
select set_config('m.og_effort',(select case when efforts='[]'::jsonb then 'medium' else efforts->>0 end
  from atum_private.provider_connection_models where provider='opencode_go' and model=current_setting('m.og_model')),true);
set local role service_role;
select atum.matrix_model_destination_write(current_setting('m.owner')::uuid,
  current_setting('m.agent')::uuid,jsonb_build_object('profile','atum.model-choice/1.5',
    'requestId','60410000-0000-4000-8000-000000000032','expectedRevision',1,
    'policyDigest',current_setting('r.digest'),'choice',jsonb_build_object('destination','cloud',
      'source','opencode_go','model',current_setting('m.og_model'),'effort',current_setting('m.og_effort'))));
select set_config('m.mac_opencode_err',pg_temp.err_detail($$select pg_temp.mac_occ(jsonb_build_object('operation','dispatch',
  'executorId',current_setting('m.executor'),'protocol',3,'leaseToken',current_setting('m.lease_id'),
  'occurrenceId',current_setting('m.occ1')))$$),true);
reset role;

select is(current_setting('m.mac_opencode_err'),
  'P0001/matrix_denied/provider_unavailable','signed Mac opencode_go dispatch refuses before commit');
select is((select state from atum_private.cloud_occurrences where id=current_setting('m.occ1')::uuid),
  'claimed','refused signed Mac opencode_go dispatch leaves occurrence claimed');
select is((select count(*)::int from atum_private.cloud_model_grants where invocation=current_setting('m.occ1')::uuid),
  0,'refused signed Mac opencode_go dispatch creates no model grant');

delete from atum_private.matrix_subscription_model_choices
  where owner=current_setting('m.owner')::uuid and agent=current_setting('m.agent')::uuid;
set local role service_role;
select set_config('m.mac_atum',pg_temp.mac_occ(jsonb_build_object('operation','dispatch',
  'executorId',current_setting('m.executor'),'protocol',3,'leaseToken',current_setting('m.lease_id'),
  'occurrenceId',current_setting('m.occ1')))::text,true);
reset role;
select is(current_setting('m.mac_atum')::jsonb->>'state','dispatched','signed Mac occurrence still dispatches cleanly under managed Atum');
select ok(current_setting('m.mac_atum')::jsonb#>>'{grants,model,source}' is null
  and current_setting('m.mac_atum')::jsonb#>>'{grants,model,funding}' in ('trial','wallet'),
  'managed Atum Mac occurrence retains trial/wallet funding without subscription source');

select * from finish();
rollback;
