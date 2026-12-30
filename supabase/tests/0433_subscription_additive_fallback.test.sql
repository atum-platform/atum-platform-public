-- 0433: additive fallback, subscription exemption and managed background billing.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
begin execute p_sql;return 'no error';exception when others then return sqlstate||'/'||sqlerrm||'/';end $$;
select set_config('r.digest',(select policy_digest from atum_private.matrix_model_policy where singleton),true);

-- One owner Mac and one foreign Mac. No credential-shaped column exists in any relay table.
select set_config('r.other',atum.matrix_resolve_principal('https://relay.test/','RELAY-OTHER')->>'principal',true);
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
    identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
    matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state,created_at,revoked_at)
select id,owner,label,'26.6.2',identity_key,atum_private.key_id(identity_key),approval_key,
  atum_private.key_id(approval_key),'@owner:authority.test',matrix_device,
  'aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,array['terminal'],array['test-controller'],'active',clock_timestamp(),null
from (values
  ('33600000-0000-4000-8000-000000000001'::uuid,current_setting('f.owner')::uuid,'Relay Mac','RELAY-MAC',decode(repeat('51',91),'hex'),decode(repeat('52',91),'hex')),
  ('33600000-0000-4000-8000-000000000002'::uuid,current_setting('r.other')::uuid,'Other Mac','OTHER-MAC',decode(repeat('61',91),'hex'),decode(repeat('62',91),'hex'))
) d(id,owner,label,matrix_device,identity_key,approval_key);

select ok((select bool_and(relrowsecurity) from pg_class where oid in (
  'atum_private.chatgpt_relays'::regclass,'atum_private.chatgpt_relay_models'::regclass,
  'atum_private.chatgpt_relay_requests'::regclass,'atum_private.chatgpt_relay_audit'::regclass,
  'atum_private.matrix_chatgpt_model_choices'::regclass)),
  'every relay and source-choice table has RLS');
select ok(not has_table_privilege('service_role','atum_private.chatgpt_relays','SELECT')
  and has_function_privilege('service_role','atum.chatgpt_relay_enable(uuid,jsonb)','EXECUTE')
  and not has_function_privilege('authenticated','atum.chatgpt_relay_enable(uuid,jsonb)','EXECUTE'),
  'only service composition reaches the owner relay functions');
select ok(has_function_privilege('service_role','atum.matrix_model_destination_write(uuid,uuid,jsonb)','EXECUTE')
  and not has_function_privilege('atum_drive_ingress','atum.matrix_model_destination_write(uuid,uuid,jsonb)','EXECUTE')
  and not has_function_privilege('public','atum.matrix_model_destination_write(uuid,uuid,jsonb)','EXECUTE')
  and has_function_privilege('ledger_service','atum.cloud_model_grant_check(text,uuid,text)','EXECUTE')
  and not has_function_privilege('service_role','atum.cloud_model_grant_check(text,uuid,text)','EXECUTE')
  and not has_function_privilege('atum_drive_ingress','atum.cloud_model_grant_check(text,uuid,text)','EXECUTE')
  and not has_function_privilege('public','atum.cloud_model_grant_check(text,uuid,text)','EXECUTE')
  and not has_function_privilege('public','atum_private.matrix_model_grant_resolve(uuid,uuid)','EXECUTE')
  and not has_function_privilege('public','atum_private.matrix_model_apply_grant(jsonb,uuid)','EXECUTE')
  and not has_function_privilege('public','atum_private.matrix_model_destination_snapshot(uuid,uuid)','EXECUTE')
  and not has_function_privilege('public','atum_private.cloud_health_retention(integer)','EXECUTE'),
  '0336 keeps model functions on their reviewed roles and every private wrapper private');
select is(atum.chatgpt_relay_status(current_setting('f.owner')::uuid)->>'state','disabled',
  'a fresh account has no relay');
select is(atum.chatgpt_relay_status(current_setting('f.owner')::uuid)->>'revision','0',
  'a fresh account begins at revision zero');
select matches(pg_temp.err($$select atum.chatgpt_relay_enable(current_setting('f.owner')::uuid,
  jsonb_build_object('profile','atum.chatgpt-relay/1','requestId','33600000-0000-4000-8000-000000000010',
    'deviceServiceId','33600000-0000-4000-8000-000000000002','models',jsonb_build_array(
      jsonb_build_object('id','gpt-5.6-luna','displayName','GPT-5.6 Luna','efforts','["low","medium","high"]'::jsonb,
        'defaultEffort','medium','contextBudget',196608,'outputBudget',16384))))$$),
  '^P0001/matrix_not_found/','another owner Mac cannot serve this owner');

-- Exercise the actual Shell RPC role, rather than only inspecting EXECUTE grants.
set local role service_role;
create temporary table enabled as select atum.chatgpt_relay_enable(current_setting('f.owner')::uuid,
  jsonb_build_object('profile','atum.chatgpt-relay/1','requestId','33600000-0000-4000-8000-000000000011',
    'deviceServiceId','33600000-0000-4000-8000-000000000001','models',jsonb_build_array(
      jsonb_build_object('id','gpt-5.6-luna','displayName','GPT-5.6 Luna','efforts','["low","medium","high"]'::jsonb,
        'defaultEffort','medium','contextBudget',196608,'outputBudget',16384)))) as r;
select atum.chatgpt_relay_status(current_setting('f.owner')::uuid);
reset role;
select is((select r->>'state' from enabled),'enabled','the owner enables this Mac');
select is((select r->>'revision' from enabled),'1','the first relay selection is revision one');
select is((select r->>'deviceServiceId' from enabled),'33600000-0000-4000-8000-000000000001',
  'the status names only the selected device service');
select is(jsonb_array_length((select r->'models' from enabled)),1,'safe model metadata is account-wide');
select ok((select r::text !~* '(refresh|access.?token|authorization|oauth|secret|content)' from enabled),
  'status contains no OAuth material or content');
select is((select count(*)::int from atum_private.chatgpt_relays where owner=current_setting('f.owner')::uuid),1,
  'one owner has exactly one relay row');
select is((select count(*)::int from atum_private.chatgpt_relay_audit where owner=current_setting('f.owner')::uuid
  and action='enable' and model_count=1),1,'enable is audited with metadata only');
select is(atum.chatgpt_relay_enable(current_setting('f.owner')::uuid,
  jsonb_build_object('profile','atum.chatgpt-relay/1','requestId','33600000-0000-4000-8000-000000000011',
    'deviceServiceId','33600000-0000-4000-8000-000000000001','models',jsonb_build_array(
      jsonb_build_object('id','gpt-5.6-luna','displayName','GPT-5.6 Luna','efforts','["low","medium","high"]'::jsonb,
        'defaultEffort','medium','contextBudget',196608,'outputBudget',16384))))->>'revision','1',
  'an exact enable replay does not advance revision');
select matches(pg_temp.err($$select atum.chatgpt_relay_enable(current_setting('f.owner')::uuid,
  jsonb_build_object('profile','atum.chatgpt-relay/1','requestId','33600000-0000-4000-8000-000000000011',
    'deviceServiceId','33600000-0000-4000-8000-000000000001','models',jsonb_build_array(
      jsonb_build_object('id','gpt-5.6-sol','displayName','GPT-5.6 Sol','efforts','[]'::jsonb,
        'defaultEffort','medium','contextBudget',196608,'outputBudget',16384))))$$),
  '^PT409/request_conflict/','a replay id cannot change relay metadata');

-- Cloud source choice and zero-Proton device-bound grant.
create temporary table choice as select atum.matrix_model_destination_write(current_setting('f.owner')::uuid,
  current_setting('f.agent')::uuid,jsonb_build_object('profile','atum.model-choice/1.5',
    'requestId','33600000-0000-4000-8000-000000000020','expectedRevision',0,
    'policyDigest',current_setting('r.digest'),'choice',jsonb_build_object('destination','cloud',
      'source','chatgpt_plan','model','gpt-5.6-luna','effort','medium'))) as r;
select is((select r->>'profile' from choice),'atum.model-choice/1.5','the cloud choice uses the R2 profile');
select is((select r#>>'{choices,0,source}' from choice),'chatgpt_plan','the stored choice keeps its source');
select is(atum_private.matrix_model_grant_resolve(current_setting('f.owner')::uuid,
  current_setting('f.agent')::uuid)->>'relayDeviceServiceId','33600000-0000-4000-8000-000000000001',
  'grant resolution binds the selected relay Mac');
select is(atum_private.matrix_model_grant_resolve(current_setting('f.owner')::uuid,
  current_setting('f.agent')::uuid)->>'maxTurnMicroProtons','0','a ChatGPT-plan grant costs zero Protons');
select is(atum_private.matrix_model_apply_grant(jsonb_build_object('grants',jsonb_build_object('model',
  jsonb_build_object('token','synthetic','expiresAt',1))),current_setting('f.invocation')::uuid)
  #>>'{grants,model,source}','chatgpt_plan','dispatch carries the relay source');
select is((select array_agg(key order by key) from jsonb_object_keys(
  atum_private.matrix_model_apply_grant(jsonb_build_object('grants',jsonb_build_object('model',
    jsonb_build_object('token','synthetic','expiresAt',1))),current_setting('f.invocation')::uuid)
    #>'{grants,model}') key),
  array['alias','aliases','contextBudget','effort','expiresAt','maxTurnMicroProtons','model',
    'outputBudget','policyDigest','relayDeviceServiceId','relayRevision','source','token']::text[],
  'the relay dispatch exposes only the frozen source-specific grant keys');
select is((select model_source from atum_private.cloud_model_grants where invocation=current_setting('f.invocation')::uuid),
  'chatgpt_plan','the grant row stores the relay source');
select is((select relay_device_service_id::text from atum_private.cloud_model_grants
  where invocation=current_setting('f.invocation')::uuid),'33600000-0000-4000-8000-000000000001',
  'the grant row is device-bound');
select is((select model_max_turn_micro_protons from atum_private.cloud_model_grants
  where invocation=current_setting('f.invocation')::uuid),0::bigint,'the stored grant has the zero-Proton sentinel');
select is(atum.cloud_model_grant_check((select token_digest from atum_private.cloud_model_grants
  where invocation=current_setting('f.invocation')::uuid),'16100000-0000-4000-8000-000000000001',repeat('c',64))->>'state',
  'revoked','the managed Proton gateway refuses a ChatGPT relay grant');
select matches(pg_temp.err($$update atum_private.cloud_model_grants set model_max_turn_micro_protons=1
  where invocation=current_setting('f.invocation')::uuid$$),'^23514/',
  'a relay grant cannot gain a Proton ceiling');


-- C4: reach the cap with a real Atum charge, then test both admission paths.
insert into atum_private.matrix_model_destination_state(owner,agent,revision,daily_protons)
 values(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,1,1)
 on conflict(owner,agent) do update set daily_protons=1;
insert into atum.cloud_admission_model_calls(reservation,request_key,alias,ceiling_micro_protons,charged_micro_protons)
 select reservation,'cap-fixture','default',1000000,1000000 from atum_private.cloud_model_grants
 where invocation=current_setting('f.invocation')::uuid;
-- Permit another reservation so this assertion isolates the daily cap.
update atum.cloud_trial_offers set concurrent_tasks=5 where version=161;
select is(atum.cloud_admission_reserve(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
 jsonb_build_object('kind','turn','roomId','!files:test','eventId','$free-chat'),'433:free-chat',600,60)->>'state',
 'reserved','healthy subscription chat admitted even at the daily cap');
select is(atum.cloud_admission_reserve(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
 jsonb_build_object('kind','occurrence','occurrenceId',gen_random_uuid()),'433:capped-background',600,60)->>'reason',
 'daily_cap_exhausted','background still refuses at the ordinary daily cap');
select is(atum_private.matrix_model_daily_spend(current_setting('f.agent')::uuid,
 (clock_timestamp() at time zone 'Asia/Ho_Chi_Minh')::date)->>'usedProtons','1',
 'subscription admission adds no model spend');
select is(atum.cloud_admission_model_reserve((select id from atum.cloud_admission_reservations where idempotency_key='433:free-chat'),
 '433:capped-fallback','default',100)->>'reason','daily_cap_exhausted','managed fallback still refuses at daily cap');
select is(atum.cloud_admission_reserve(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
 '{}'::jsonb,'433:unknown-kind',600,60)->>'reason','daily_cap_exhausted','missing subject kind cannot bypass daily cap');
update atum_private.chatgpt_relays set state='disabled',device_service_id=null,selected_at=null,disabled_at=clock_timestamp() where owner=current_setting('f.owner')::uuid;
select is(atum.cloud_admission_reserve(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
 jsonb_build_object('kind','turn','roomId','!files:test','eventId','$offline'),'433:offline',600,60)->>'reason',
 'daily_cap_exhausted','unavailable subscription is admitted only under ordinary Atum limits');
update atum_private.chatgpt_relays set state='enabled',device_service_id='33600000-0000-4000-8000-000000000001',selected_at=clock_timestamp(),disabled_at=null where owner=current_setting('f.owner')::uuid;
delete from atum.cloud_admission_reservations where idempotency_key='433:free-chat';
delete from atum.cloud_admission_model_calls where request_key='cap-fixture';

update atum_private.matrix_model_destination_state set daily_protons=200000 where owner=current_setting('f.owner')::uuid and agent=current_setting('f.agent')::uuid;

-- Owner 11-10 additive-only ruling: only admission changes, never the saved choice.
create function pg_temp.fallback(reason text,credential text default repeat('c',64),lease text default null) returns jsonb
language sql as $$ select atum.cloud_controller_model_fallback('16100000-0000-4000-8000-000000000001',credential,
 current_setting('f.executor')::uuid,jsonb_build_object('executorId',current_setting('f.executor'),
 'leaseToken',coalesce(lease,(select r->>'leaseToken' from fl)),'invocationId',current_setting('f.invocation'),
 'token',(select cloud_controller_operation#>>'{grants,model,token}' from fd),'reason',reason)) $$;
select matches(pg_temp.err($$select pg_temp.fallback('subscription_refused',repeat('d',64))$$),'^P0001/matrix_denied/', 'wrong credential cannot exchange');
select matches(pg_temp.err($$select pg_temp.fallback('subscription_refused',repeat('c',64),'11111111-1111-4111-8111-111111111111')$$),'^P0001/matrix_denied/', 'wrong lease cannot exchange');
select matches(pg_temp.err($$select pg_temp.fallback('made_up')$$),'^P0001/matrix_invalid/', 'unknown reason refused');
insert into atum_private.cloud_invocation_stops(invocation,owner) values(current_setting('f.invocation')::uuid,current_setting('f.owner')::uuid);
select matches(pg_temp.err($$select pg_temp.fallback('subscription_refused')$$),'^P0001/matrix_denied/','actual turn Stop cannot be bypassed by fallback');
select is((select model_source from atum_private.cloud_model_grants where invocation=current_setting('f.invocation')::uuid),'chatgpt_plan','refused exchange rolls all token and authority changes back');
delete from atum_private.cloud_invocation_stops where invocation=current_setting('f.invocation')::uuid;
update atum_private.cloud_model_grants set stopped_at=clock_timestamp() where invocation=current_setting('f.invocation')::uuid;
select matches(pg_temp.err($$select pg_temp.fallback('subscription_refused')$$),'^P0001/matrix_denied/','unexplained stopped marker cannot be cleared');
update atum_private.chatgpt_relays set revision=revision+1 where owner=current_setting('f.owner')::uuid;
create temporary table fallback_result as select pg_temp.fallback('subscription_refused') r;
select is((select model_source from atum_private.cloud_model_grants where invocation=current_setting('f.invocation')::uuid),'atum','failed interactive subscription becomes managed');
select ok((select r#>>'{grants,model,token}' from fallback_result) <> (select cloud_controller_operation#>>'{grants,model,token}' from fd),'exchange rotates token');
select is(atum.cloud_model_grant_check(encode(digest((select cloud_controller_operation#>>'{grants,model,token}' from fd),'sha256'),'hex'),
 '16100000-0000-4000-8000-000000000001',repeat('c',64))->>'state','revoked','subscription token never accepted at managed gateway');
select is(atum.cloud_model_grant_check(encode(digest((select r#>>'{grants,model,token}' from fallback_result),'sha256'),'hex'),
 '16100000-0000-4000-8000-000000000001',repeat('c',64))->>'state','active','fresh managed token passes native live gateway check');
select is((select subscription_fallback_reason from atum.cloud_admission_reservations where id=(select reservation from atum_private.cloud_model_grants where invocation=current_setting('f.invocation')::uuid)),
 'subscription_refused','reservation retains explicit fallback reason');
select is((select r#>>'{budget,reservationId}' from fallback_result),(select cloud_controller_operation#>>'{budget,reservationId}' from fd),'fallback reuses the funded turn reservation');
select is(atum.cloud_admission_model_reserve((select (r#>>'{budget,reservationId}')::uuid from fallback_result),
 'fallback:managed-call','default',100)->>'state','reserved','fallback uses the ordinary model reservation');
select is(atum.cloud_admission_charge((select (r#>>'{budget,reservationId}')::uuid from fallback_result),
 'fallback:managed-call',80)->>'chargedMicroProtons','80','fallback usage produces an ordinary charged receipt');
select is(atum.cloud_admission_model_reserve((select (r#>>'{budget,reservationId}')::uuid from fallback_result),
 'fallback:over-budget','default',999999999999)->>'reason','budget_exhausted','fallback cannot bypass the existing model ceiling');
select matches(pg_temp.err($$select pg_temp.fallback('subscription_timeout')$$),'^P0001/matrix_denied/','a second exchange is refused');
select is(atum_private.matrix_model_grant_resolve(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid)->>'source','chatgpt_plan','fallback preserves saved subscription choice');

insert into atum_private.cloud_occurrences(id,owner,agent,executor,schedule_id,occurrence_at_ms,definition_digest,
 catchup_window_ms,room,state,lease_token,expires_at)
select g.invocation,g.owner,g.agent,g.executor,'fallback-background',floor(extract(epoch from clock_timestamp())*1000),repeat('a',64),
 120000,'!files:test','claimed',g.lease_token,g.expires_at from atum_private.cloud_model_grants g where invocation=current_setting('f.invocation')::uuid;
select matches(pg_temp.err($$select atum_private.matrix_model_apply_grant((select cloud_controller_operation from fd),current_setting('f.invocation')::uuid)$$),
 '^P0001/matrix_denied/','unattended chatgpt_plan occurrence refuses without managed fallback (0604)');
select is((select subscription_fallback_reason from atum.cloud_admission_reservations where id=(select reservation from atum_private.cloud_model_grants where invocation=current_setting('f.invocation')::uuid)),
 'subscription_refused','unattended dispatch does not record managed fallback');
delete from atum_private.cloud_occurrences where id=current_setting('f.invocation')::uuid;
delete from atum_private.chatgpt_relay_models where owner=current_setting('f.owner')::uuid;
select ok(atum_private.matrix_model_apply_grant((select cloud_controller_operation from fd),current_setting('f.invocation')::uuid)#>>'{grants,model,source}' is null,
 'unavailable subscription is admitted on managed before sandbox startup');
select is((select subscription_fallback_reason from atum.cloud_admission_reservations where id=(select reservation from atum_private.cloud_model_grants where invocation=current_setting('f.invocation')::uuid)),
 'subscription_unavailable','pre-start fallback reason recorded');
-- Synthetic native grant bytes for the optional actual controller-reader seam.
select 'FALLBACK_DISPATCH_BYTES:'||(select r::text from fallback_result);
select * from finish();
rollback;
