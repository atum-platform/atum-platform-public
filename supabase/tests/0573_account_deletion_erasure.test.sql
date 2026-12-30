-- Local/hosted disposable DB only. Synthetic fixtures; no external effects.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
create function pg_temp.err(q text) returns text language plpgsql as $$
begin execute q;return 'no error';exception when others then return sqlerrm;end $$;
create function pg_temp.erase() returns text language sql as $$
 select atum_private.account_deletion_operator_step(current_setting('e.request')::uuid,
 'principal','verified','ops.erasure.test') $$;
create function pg_temp.ready() returns void language sql as $$
 select atum_private.account_deletion_operator_shutdown(current_setting('e.request')::uuid,'ops.erasure.test',
 atum_private.account_deletion_runtime_bindings(current_setting('e.request')::uuid),
 '{"drained":true,"stopped":true,"credentialsRevoked":true,"storageFenced":true,"workspaceReconciled":true}') $$;

select set_config('e.owner',atum.matrix_resolve_principal_named('https://erasure.test','ERASE489','Erasure Person')->>'principal',true);
select set_config('e.other',atum.matrix_resolve_principal('https://erasure.test','OTHER489')->>'principal',true);
select set_config('e.agent',atum.matrix_assign_agent(current_setting('e.owner')::uuid,'https://erasure.test',
 'erasure-agent','@erasure-agent:erasure.test')::text,true);
select set_config('e.other_agent',atum.matrix_assign_agent(current_setting('e.other')::uuid,'https://erasure.test',
 'other-agent','@other-agent:erasure.test')::text,true);
select set_config('e.assistant',(select id::text from atum.assistants where principal=current_setting('e.agent')::uuid),true);
-- Membership fixture for private CoS completion refusals.
insert into atum_private.company_creation_allowlist(principal,note) values(current_setting('e.other')::uuid,'0489 fixture')
 on conflict do nothing;
select set_config('e.company',atum.company_workspace_command_v11(current_setting('e.other')::uuid,'create',null,
 jsonb_build_object('requestId',gen_random_uuid(),'displayName','Erasure Fixture Co'))#>>'{company,id}',true);
select atum.company_workspace_command(current_setting('e.other')::uuid,'invite',current_setting('e.company')::uuid,
 jsonb_build_object('requestId',gen_random_uuid(),'memberPrincipal',current_setting('e.owner'),'role','member'));
select atum.company_workspace_command_v11(current_setting('e.owner')::uuid,'accept',current_setting('e.company')::uuid,
 jsonb_build_object('requestId',gen_random_uuid(),'invitationId',(select invitation from atum_private.company_memberships
 where company=current_setting('e.company')::uuid and member=current_setting('e.owner')::uuid)));
select set_config('e.pair',(select membership_incarnation::text from atum_private.company_private_cos_pairs
 where company=current_setting('e.company')::uuid and member=current_setting('e.owner')::uuid and state<>'retired'),true);
select set_config('e.cos','48900000-0000-4000-8000-000000000008',true);
insert into atum.principals(id,kind) values(current_setting('e.cos')::uuid,'agent');
insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user) values
 (current_setting('e.company')::uuid,current_setting('e.cos')::uuid,
 'https://erasure.test','private-cos','@private-cos:erasure.test');
-- Continuing company content authored by the deleting person must survive.
insert into atum.principals(id,kind) values('48900000-0000-4000-8000-000000000001','organization'),
 ('48900000-0000-4000-8000-000000000002','agent');
insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user) values
 ('48900000-0000-4000-8000-000000000001','48900000-0000-4000-8000-000000000002',
 'https://erasure.test','company-agent','@company-agent:erasure.test');
insert into atum_private.agent_runtime(agent,owner) values
 (current_setting('e.agent')::uuid,current_setting('e.owner')::uuid),
 (current_setting('e.other_agent')::uuid,current_setting('e.other')::uuid),
 ('48900000-0000-4000-8000-000000000002','48900000-0000-4000-8000-000000000001');
-- A second runtime exercises billing without reassigning this person's
-- one Matrix default agent or changing its controller-specific job fixture.
select set_config('e.billing_agent',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values(current_setting('e.billing_agent')::uuid,'agent');
insert into atum_private.agent_runtime(agent,owner,runtime,computer) values(
 current_setting('e.billing_agent')::uuid,current_setting('e.owner')::uuid,'hermes',gen_random_uuid());
select ok(atum_private.hermes_runtime_enrollment_allowed(current_setting('e.owner')::uuid,current_setting('e.billing_agent')::uuid,'chat'),
 'locked billing admission accepts an active owner with a running runtime');
-- Only the deletion fence is new: an ordinary owner keeps the pre-D2
-- enrollment result while its runtime is draining or stopped (rotation).
update atum_private.agent_runtime set desired='stopped' where agent=current_setting('e.billing_agent')::uuid;
select ok(atum_private.hermes_runtime_enrollment_allowed(current_setting('e.owner')::uuid,current_setting('e.billing_agent')::uuid,'chat'),
 'billing admission keeps the pre-deletion runtime predicate for ordinary owners');
update atum_private.agent_runtime set desired='running' where agent=current_setting('e.billing_agent')::uuid;
select ok(not has_function_privilege('authenticated','atum_private.hermes_runtime_enrollment_allowed(uuid,uuid,text)','execute')
 and has_function_privilege('service_role','atum_private.hermes_runtime_enrollment_allowed(uuid,uuid,text)','execute'),
 'billing authority is unavailable to clients');
-- One real routine creates its job projection and immutable definition.
insert into atum_private.agent_routines(owner,assistant,agent,title,instruction,schedule,timezone,enabled,notifications)
 values(current_setting('e.owner')::uuid,current_setting('e.assistant')::uuid,current_setting('e.agent')::uuid,
 'Private routine','Synthetic private instructions','{"kind":"daily","hour":9,"minute":0}','UTC',true,false);
select set_config('e.job',(select job_id from atum_private.agent_jobs where owner=current_setting('e.owner')::uuid limit 1),true);
insert into atum_private.agent_job_arms(owner,assistant,agent,job_id,definition_revision,definition_digest,
 execution_generation,occurrence_at_ms,trigger_kind,catchup_window_ms,state)
 select owner,assistant,agent,job_id,definition_revision,definition_digest,1,0,'scheduled',120000,'armed'
 from atum_private.agent_jobs where job_id=current_setting('e.job');
insert into atum_private.agent_management_proposals(id,owner,owner_kind,requester,visibility,operation,intent,
 request_id,created_at,expires_at) values('48900000-0000-4000-8000-000000000003',
 current_setting('e.owner')::uuid,'person',current_setting('e.owner')::uuid,'requester','create',
 '{"displayName":"Synthetic private name"}',gen_random_uuid(),now(),now()+interval '24 hours');
insert into atum_private.agent_management_proposals(id,owner,owner_kind,requester,visibility,operation,intent,
 request_id,created_at,expires_at) values
 ('48900000-0000-4000-8000-000000000009',current_setting('e.company')::uuid,'company',
 current_setting('e.owner')::uuid,'requester','propose_hire','{"private":"draft"}',gen_random_uuid(),now(),now()+interval '24 hours'),
 ('48900000-0000-4000-8000-000000000010',current_setting('e.company')::uuid,'company',
 current_setting('e.owner')::uuid,'company','propose_hire','{"shared":"draft"}',gen_random_uuid(),now(),now()+interval '24 hours'),
 ('48900000-0000-4000-8000-000000000011',current_setting('e.company')::uuid,'company',
 current_setting('e.other')::uuid,'requester','propose_hire','{"private":"other draft"}',gen_random_uuid(),now(),now()+interval '24 hours');
-- A consumed company proposal and a log-linked company proposal are retained.
-- 0446 log links live in origins, not in a proposal_id column on the log.
insert into atum_private.agent_management_proposals(id,owner,owner_kind,requester,visibility,operation,intent,
 request_id,created_at,expires_at,state) values
 ('48900000-0000-4000-8000-000000000013',current_setting('e.company')::uuid,'company',
 current_setting('e.owner')::uuid,'requester','propose_hire','{"private":"consumed"}',gen_random_uuid(),now(),now()+interval '24 hours','consumed'),
 ('48900000-0000-4000-8000-000000000014',current_setting('e.company')::uuid,'company',
 current_setting('e.owner')::uuid,'requester','propose_hire','{"private":"logged"}',gen_random_uuid(),now(),now()+interval '24 hours','consumed');
insert into atum_private.agent_management_actions(owner,request_id,proposal_id,quote,definition_digest,
 confirmed_by,confirmed_at,expires_at) values(current_setting('e.company')::uuid,gen_random_uuid(),
 '48900000-0000-4000-8000-000000000013','{"amountMicroProtons":0}',repeat('b',64),
 current_setting('e.owner')::uuid,now(),now()+interval '24 hours');
insert into atum_private.agent_management_log(id,owner,person,operation) values
 ('48900000-0000-4000-8000-000000000015',current_setting('e.company')::uuid,current_setting('e.owner')::uuid,'propose_hire');
insert into atum_private.agent_management_origins(person,owner,agent,proposal_id,log_id) values
 (current_setting('e.owner')::uuid,current_setting('e.company')::uuid,current_setting('e.cos')::uuid,
 '48900000-0000-4000-8000-000000000014','48900000-0000-4000-8000-000000000015');
update atum.assistants set title='Synthetic private title',mark_shape='heart',mark_color='pink'
 where id=current_setting('e.assistant')::uuid;
insert into atum_private.agent_management_actions(owner,request_id,proposal_id,quote,definition_digest,
 confirmed_by,confirmed_at,expires_at) values(current_setting('e.owner')::uuid,gen_random_uuid(),
 '48900000-0000-4000-8000-000000000003','{"amountMicroProtons":0}',repeat('b',64),
 current_setting('e.owner')::uuid,now(),now()+interval '24 hours');
insert into atum_private.agent_management_log(id,owner,person,operation,before_value,after_value) values
 ('48900000-0000-4000-8000-000000000004',current_setting('e.owner')::uuid,current_setting('e.owner')::uuid,
 'settings','{"private":"before"}','{"private":"after"}'),
 ('48900000-0000-4000-8000-000000000005','48900000-0000-4000-8000-000000000001',
 current_setting('e.owner')::uuid,'settings','{"company":"before"}','{"company":"after"}');
insert into atum_private.agent_management_origins(person,owner,agent,proposal_id,log_id) values
 (current_setting('e.owner')::uuid,current_setting('e.owner')::uuid,current_setting('e.agent')::uuid,
 '48900000-0000-4000-8000-000000000003','48900000-0000-4000-8000-000000000004');
insert into atum_private.agent_management_tools(assistant_id,tools,revision) values
 (current_setting('e.assistant')::uuid,'["synthetic-tool"]',1);
select is(pg_temp.err($$delete from atum_private.agent_management_proposals where id='48900000-0000-4000-8000-000000000003'$$),
 'management_immutable','ordinary proposal delete is immutable');
select is(pg_temp.err($$delete from atum_private.agent_management_actions where owner=current_setting('e.owner')::uuid$$),
 'management_immutable','ordinary action delete is immutable');
select is(pg_temp.err($$delete from atum_private.agent_management_log where id='48900000-0000-4000-8000-000000000004'$$),
 'management_immutable','ordinary log delete is immutable');
insert into atum_private.agent_hire_seats(owner,assistant_id,price_micro_protons,billing_anchor,
 period_start,period_end,next_attempt_at) values(current_setting('e.owner')::uuid,current_setting('e.assistant')::uuid,
 60000000000,now(),now(),now()+interval '30 days',now()+interval '30 days');
-- Frozen copy: ordinary projection updates still fail before operator preparation.
update atum_private.agent_runtime set mac_jobs_closed=true,mac_jobs_export='{"private":"frozen instructions"}'
 where agent=current_setting('e.agent')::uuid;
select is(pg_temp.err($$update atum_private.agent_jobs set enabled=false where job_id=current_setting('e.job')$$),
 'mac_jobs_export_frozen','ordinary frozen projection remains immutable');

select ledger.topup(current_setting('e.owner')::uuid,10000,'erasure489-credit','erasure489-credit');
select set_config('e.hold',(ledger.hold(current_setting('e.owner')::uuid,100,'usage','erasure489-hold')->>'hold'),true);
select set_config('e.refill_hold',(ledger.hold(current_setting('e.owner')::uuid,100,'usage','erasure489-refill')->>'hold'),true);

insert into atum_private.agent_runtime_credentials(digest,agent,generation,computer,incarnation,audience,expires_at)
 values(repeat('9',64),current_setting('e.agent')::uuid,1,gen_random_uuid(),gen_random_uuid(),'owner',clock_timestamp());
-- Use the D1 transaction order and exact receipt checks.
select set_config('e.request',gen_random_uuid()::text,true);
insert into atum_private.account_deletion_requests(id,principal,idempotency_key,body_digest,recovery_bearer_hash,
 status_token_hash,mas_subject,completes_by,apple_code_presented)
 values(current_setting('e.request')::uuid,current_setting('e.owner')::uuid,'erasure489',repeat('a',64),repeat('b',64),
 repeat('c',64),'ERASE489',clock_timestamp()+interval '29 days',false);
update atum.principals set state='deleting' where id=current_setting('e.owner')::uuid;
select atum.account_deletion_confirm_lock(current_setting('e.request')::uuid,repeat('c',64));
select ok(not atum_private.hermes_runtime_enrollment_allowed(current_setting('e.owner')::uuid,current_setting('e.billing_agent')::uuid,'chat'),
 'billing admission fails after the principal fence and before shutdown preparation');
insert into atum_private.account_deletion_steps(request,system,ordinal,state)
 select current_setting('e.request')::uuid,s,o,case when s='principal' then 'running' else 'done' end
 from unnest(array['turns_and_cloud','apps_and_agents','drive','knowledge','storage','commerce',
 'apple_and_google','matrix','telemetry','principal']) with ordinality t(s,o);
select ok((select current_setting('e.agent')::uuid=any(agents) and current_setting('e.assistant')::uuid=any(assistants)
 and current_setting('e.job')=any(jobs) and not '48900000-0000-4000-8000-000000000002'::uuid=any(agents)
 from atum_private.account_deletion_scopes where request=current_setting('e.request')::uuid),
 'acceptance captures personal agents, assistants and jobs, excludes company agents');
select is(pg_temp.err('select pg_temp.erase()'),'account_deletion_shutdown_unverified','S10 refuses missing shutdown proof');
select set_config('e.prepared',atum_private.account_deletion_operator_prepare(
 current_setting('e.request')::uuid,'ops.erasure.test')::text,true);
-- Host stop and harmless manifest housekeeping may write after prepare.
update atum_private.agent_runtime set updated_at=clock_timestamp(),manifest='{"synthetic":"stop metadata"}'
 where agent=current_setting('e.agent')::uuid;
select lives_ok($$select atum_private.account_deletion_operator_shutdown(current_setting('e.request')::uuid,
 'ops.erasure.test',current_setting('e.prepared')::jsonb,
 '{"drained":true,"stopped":true,"credentialsRevoked":true,"storageFenced":true,"workspaceReconciled":true}')$$,
 'updated_at and manifest writes after prepare do not invalidate shutdown');
select ok((select desired='stopped' and mac_jobs_closed and mac_jobs_export is null from atum_private.agent_runtime
 where agent=current_setting('e.agent')::uuid),'prepare stops runtime, keeps admission closed and erases frozen copy');
select is(pg_temp.err($$select atum.agent_runtime_guard(current_setting('e.owner')::uuid,
 current_setting('e.agent')::uuid,'controller',1,null)$$),'matrix_denied',
 '0455 runtime admission denies the fenced owner');
select is(pg_temp.err($$update atum_private.agent_runtime set desired='running'
 where agent=current_setting('e.agent')::uuid$$),'account_deletion_runtime_denied',
 '0567 direct runtime writes cannot reopen authority denied by 0455');
select ok((select not renewal_enabled from atum_private.agent_hire_seats
 where assistant_id=current_setting('e.assistant')::uuid),'prepare disables default assistant renewal too');
select is(pg_temp.err($$select atum_private.account_deletion_operator_shutdown(current_setting('e.request')::uuid,
 'ops.erasure.test','[]','{"stopped":true}')$$),'account_deletion_shutdown_unverified','incomplete external proof is rejected');
select pg_temp.ready();
select is(pg_temp.err($$insert into atum_private.agent_job_arms
 select * from atum_private.agent_job_arms where job_id=current_setting('e.job')$$),
 'account_deletion_work_denied','deleting owner cannot reopen a job after the fence');
select is(pg_temp.err($$select atum_private.account_deletion_erase_principal(current_setting('e.request')::uuid,
 current_setting('e.other')::uuid,'ops.erasure.test')$$),'account_deletion_operator_denied',
 'request cannot erase a different principal');
select is(pg_temp.err($$delete from atum_private.agent_management_log where id='48900000-0000-4000-8000-000000000004'$$),
 'management_immutable','no erasure capability exists outside the operator call');
-- Trusted test-only context exercises the guard used by operator callbacks.
insert into atum_private.account_deletion_erasure_context values(current_setting('e.request')::uuid,
 current_setting('e.owner')::uuid,txid_current());
select lives_ok($$update atum_private.agent_jobs set enabled=false where job_id=current_setting('e.job')$$,
 'operator context allows closed projection cleanup');
select is(pg_temp.err($$insert into atum_private.agent_jobs select * from atum_private.agent_jobs where job_id=current_setting('e.job')$$),
 'account_deletion_work_denied','operator exception refuses INSERT/new job admission');
select is(pg_temp.err($$delete from atum_private.agent_management_log where id='48900000-0000-4000-8000-000000000005'$$),
 'management_immutable','operator context cannot erase company-owned management history');
select is(pg_temp.err($$update atum_private.agent_management_proposals set intent='{}' where id='48900000-0000-4000-8000-000000000003'$$),
 'management_immutable','operator exception never permits immutable intent rewrites');
delete from atum_private.account_deletion_erasure_context;
-- Export then clear advances this generation even though export-nullness returns.
update atum_private.agent_runtime set mac_jobs_generation=mac_jobs_generation+1
 where agent=current_setting('e.agent')::uuid;
select is(pg_temp.err('select pg_temp.erase()'),'account_deletion_shutdown_unverified',
 'Mac-job generation advance after prepare and attestation invalidates S10 proof');
select set_config('e.prepared',atum_private.account_deletion_operator_prepare(current_setting('e.request')::uuid,'ops.erasure.test')::text,true);
select pg_temp.ready();
-- Proof is bound to runtime generation, not just an account-wide done flag.
update atum_private.agent_runtime set generation=generation+1 where agent=current_setting('e.agent')::uuid;
select is(pg_temp.err('select pg_temp.erase()'),'account_deletion_shutdown_unverified','generation changes invalidate proof');
select is(pg_temp.err($$select atum_private.account_deletion_operator_shutdown(current_setting('e.request')::uuid,
 'ops.erasure.test',current_setting('e.prepared')::jsonb,
 '{"drained":true,"stopped":true,"credentialsRevoked":true,"storageFenced":true,"workspaceReconciled":true}')$$),
 'account_deletion_shutdown_unverified','shutdown rejects prepared bindings after generation change');
select set_config('e.prepared',atum_private.account_deletion_operator_prepare(current_setting('e.request')::uuid,'ops.erasure.test')::text,true);
select pg_temp.ready();
update atum_private.agent_runtime set state='moving',handover=gen_random_uuid(),target_runtime='controller'
 where agent=current_setting('e.agent')::uuid;
select is(pg_temp.err('select pg_temp.erase()'),'account_deletion_shutdown_unverified','transition state change invalidates S10 proof');
select is(pg_temp.err($$select atum_private.account_deletion_operator_shutdown(current_setting('e.request')::uuid,
 'ops.erasure.test',current_setting('e.prepared')::jsonb,
 '{"drained":true,"stopped":true,"credentialsRevoked":true,"storageFenced":true,"workspaceReconciled":true}')$$),
 'account_deletion_shutdown_unverified','shutdown rejects prepared bindings after state change');
update atum_private.agent_runtime set state='active',handover=null,target_runtime=null where agent=current_setting('e.agent')::uuid;
select set_config('e.prepared',atum_private.account_deletion_operator_prepare(current_setting('e.request')::uuid,'ops.erasure.test')::text,true);
select pg_temp.ready();
insert into atum_private.hermes_usage_keys(key_hash,payer,agent,audience_type,audience_scope_id,state,sealed_key)
 values(repeat('d',64),current_setting('e.owner')::uuid,current_setting('e.agent')::uuid,'owner',
 current_setting('e.owner')::uuid,'{"final":false,"provider_disabled":false,"write_state":"idle","gateway_holds":[],"hold":null}',
 'v1.abcdefghijklmnop.abcdefghijklmnopqrstuv.synthetic');
select is(pg_temp.err('select pg_temp.erase()'),'account_deletion_keys_not_retired','live model key blocks S10');
update atum_private.hermes_usage_keys set state=state||'{"final":true}',retired_at=clock_timestamp() where key_hash=repeat('d',64);
select is(pg_temp.err('select pg_temp.erase()'),'account_deletion_keys_not_retired','final without upstream disabled readback is insufficient');
select is(pg_temp.err('select pg_temp.erase()'),'account_deletion_keys_not_retired',
 'a historical disable without current erasure readback is insufficient');
update atum_private.hermes_usage_keys set account_deletion_verified_at=clock_timestamp(),
 state=state||'{"provider_disabled":true,"hold":{"id":"synthetic"}}' where key_hash=repeat('d',64);
select is(pg_temp.err('select pg_temp.erase()'),'account_deletion_holds_unresolved','unresolved native key hold blocks S10');
select ok((select sealed_key is not null from atum_private.hermes_usage_keys where key_hash=repeat('d',64)),
 'refused erasure preserves key ciphertext for retirement/recovery');
update atum_private.hermes_usage_keys set state=state||'{"hold":null,"gateway_holds":[["synthetic",1]]}' where key_hash=repeat('d',64);
select is(pg_temp.err('select pg_temp.erase()'),'account_deletion_holds_unresolved','gateway hold blocks S10');
update atum_private.hermes_usage_keys set state=state||'{"gateway_holds":[]}' where key_hash=repeat('d',64);
select is(pg_temp.err('select pg_temp.erase()'),'account_deletion_holds_unresolved','open native ledger hold blocks S10');
select ledger.release(current_setting('e.hold')::uuid,'erasure489-release');
insert into atum_private.hermes_consumer_holds(hold,key_hash,operation) values
 (current_setting('e.hold')::uuid,repeat('d',64),'{"kind":"synthetic_financial_evidence","receipt":"retained"}');
insert into atum_private.hermes_gateway_refills(key_hash,request_id,hold,amount,payer,audience_type,audience_scope_id)
 values(repeat('d',64),'erasure489-refill',current_setting('e.refill_hold')::uuid,100,
 current_setting('e.owner')::uuid,'owner',current_setting('e.owner')::uuid);
select ledger.release(current_setting('e.refill_hold')::uuid,'erasure489-refill-release');
select is(pg_temp.err('select pg_temp.erase()'),'account_deletion_holds_unresolved',
 'unresolved refill receipt blocks S10 even after ledger release');
update atum_private.hermes_gateway_refills set outcome='refused_retired' where request_id='erasure489-refill';
select set_config('e.controller',gen_random_uuid()::text,true);
select set_config('e.executor',gen_random_uuid()::text,true);
insert into atum_private.cloud_controllers(id) values(current_setting('e.controller')::uuid);
insert into atum.matrix_executors(id,owner,agent,device,operation_id,state,kind)
 values(current_setting('e.executor')::uuid,current_setting('e.owner')::uuid,current_setting('e.agent')::uuid,
 'ERASURE489',gen_random_uuid(),'revoked','cloud');
insert into atum_private.cloud_enrollments(owner,agent,kind,executor,controller,request_id,request_hash,disclosure_version,state)
 values(current_setting('e.owner')::uuid,current_setting('e.agent')::uuid,'cloud',current_setting('e.executor')::uuid,
 current_setting('e.controller')::uuid,gen_random_uuid(),repeat('e',64),1,'revoking');
select is(pg_temp.err('select pg_temp.erase()'),'account_deletion_enrollments_unrevoked','revoking enrollment blocks S10');
update atum_private.cloud_enrollments set state='revoked' where executor=current_setting('e.executor')::uuid;
-- Exercise the standalone S1/S2 retirement, before S10's internal callback.
select lives_ok($$select atum_private.account_deletion_operator_retire(current_setting('e.request')::uuid,'ops.erasure.test')$$,
 'standalone operator retirement accepts the deleting owner');
select ok((select status='retired' and not is_default and title is null
 and mark_shape=atum_private.assistant_default_mark_shape(id)
 and mark_color=atum_private.assistant_default_mark_color(id)
 from atum.assistants where id=current_setting('e.assistant')::uuid),'standalone retirement clears personal presentation');
-- Home wrapper preserves the domain pending-offline result and tombstone.
select set_config('e.home',gen_random_uuid()::text,true);
insert into atum_private.agent_home_placements(home_id,owner_principal,agent_principal,location_kind,
 home_epoch,placement_revision,selected_generation,rollback_floor_generation)
 values(current_setting('e.home')::uuid,current_setting('e.owner')::uuid,current_setting('e.agent')::uuid,'cloud',1,1,1,1);
select is(atum_private.account_deletion_operator_home_erase(current_setting('e.request')::uuid,'ops.erasure.test',
 current_setting('e.agent')::uuid,jsonb_build_object('erasureId',gen_random_uuid(),'homeId',current_setting('e.home'),
 'expectedPlacementRevision',1,'locations',jsonb_build_array(jsonb_build_object('kind','mac','deviceServiceId',gen_random_uuid()))))->>'status',
 'pending_offline','home wrapper keeps offline physical erasure pending');
select ok(exists(select 1 from atum_private.agent_home_tombstones where home_id=current_setting('e.home')::uuid)
 and not exists(select 1 from atum_private.account_deletion_erasure_context),'home wrapper records tombstone and closes erasure context');

select is(pg_temp.err('select pg_temp.erase()'),'account_deletion_company_membership_remaining','live membership blocks S10');
select atum_private.account_deletion_operator_company(current_setting('e.request')::uuid,'ops.erasure.test');
insert into atum_private.company_private_cos_identity_jobs(membership_incarnation,company,member,agent,request,username)
 values(current_setting('e.pair')::uuid,current_setting('e.company')::uuid,current_setting('e.owner')::uuid,
 current_setting('e.cos')::uuid,gen_random_uuid(),'agent-48900000000000000000');
select is(pg_temp.err('select pg_temp.erase()'),'account_deletion_private_cos_incomplete',
 'retired pair without physical worker proof blocks S10 (also fails closed when 0404 is held)');
-- Full-history fixture: trusted physical completion facts (no external effects).
-- Keep the identity job through S10 so the company-runtime path actually runs.
update atum_private.company_private_cos_identity_jobs set teardown_state='complete',state='retired'
 where membership_incarnation=current_setting('e.pair')::uuid;
insert into atum.matrix_executors(id,owner,agent,device,operation_id,state,kind)
 select executor,company,agent,device,gen_random_uuid(),'revoked','company_private_cos'
 from atum_private.company_private_cos_identity_jobs where membership_incarnation=current_setting('e.pair')::uuid;
insert into atum_private.agent_home_placements(home_id,owner_principal,agent_principal,location_kind,
 home_epoch,placement_revision,selected_generation,rollback_floor_generation)
 select home,company,agent,'cloud',1,1,1,1 from atum_private.company_private_cos_identity_jobs
 where membership_incarnation=current_setting('e.pair')::uuid;
insert into atum_private.company_private_cos_bindings(membership_incarnation,company,member,agent,executor,home,room,profile_digest)
 select membership_incarnation,company,member,agent,executor,home,'!private-cos:erasure.test',repeat('f',64)
 from atum_private.company_private_cos_identity_jobs where membership_incarnation=current_setting('e.pair')::uuid;
select is(pg_temp.err($$select atum_private.company_private_cos_erasure_authorize_one(current_setting('e.pair')::uuid)$$),
 'matrix_denied','ordinary worker observes the 30 day hold');
select is(pg_temp.err($$select atum_private.account_deletion_operator_authorize_cos(current_setting('e.request')::uuid,
 'ops.erasure.test',gen_random_uuid(),'policy-test')$$),
 'account_deletion_private_cos_scope_denied','approval cannot target another pair');
select set_config('e.erasure',atum_private.account_deletion_operator_authorize_cos(current_setting('e.request')::uuid,
 'ops.erasure.test',current_setting('e.pair')::uuid,'policy-test')::text,true);
select ok((select purge_at>clock_timestamp() from atum_private.company_private_cos_pairs
 where membership_incarnation=current_setting('e.pair')::uuid),'request gate leaves the normal retention date intact');
select is(atum_private.account_deletion_operator_authorize_cos(current_setting('e.request')::uuid,
 'ops.erasure.test',current_setting('e.pair')::uuid,'policy-test')::text,current_setting('e.erasure'),
 'restarting the early purge returns the same native worker intent');
select is(atum.company_private_cos_erasure_claim(gen_random_uuid(),10)#>>'{items,0,erasureId}',current_setting('e.erasure'),
 'existing verified worker claims the authorized scope');
delete from atum_private.company_private_cos_erasure_intents where erasure_id=current_setting('e.erasure')::uuid;
insert into atum_private.company_erasure_generations(company,agent,host,generation,host_incarnation,home_ref) values
 (current_setting('e.company')::uuid,current_setting('e.cos')::uuid,'48900000-0000-4000-8000-000000000012',1,
 gen_random_uuid(),'sha256:'||repeat('a',64));
select set_config('e.inventory',jsonb_build_object('revision',1,'sealed',true,'runtimes',jsonb_build_array(
 jsonb_build_object('runtime',jsonb_build_object('hostId','48900000-0000-4000-8000-000000000012',
 'agentId',current_setting('e.cos'),'runtimeGeneration',1),'items',jsonb_build_array(
 jsonb_build_object('kind','home','ref','sha256:'||repeat('a',64)),
 jsonb_build_object('kind','derived','ref','synthetic private namespace')))))::text,true);

insert into atum_private.company_private_cos_erasure_intents(membership_incarnation,erasure_id,company,member,agent,executor,home,
 placement_revision,home_epoch,object_prefix,state,fenced_at,controller_fenced_at,local_cleanup_at,backup_expected_at,
 storage_empty_at,settle_until,storage_reverified_at,backup_inventory_at,backup_pending_snapshot_ids,backup_health,
 verified_at,erase_epoch,completion_receipt,native_required,native_inventory,native_discoveries,native_report)
 select membership_incarnation,current_setting('e.erasure')::uuid,company,member,agent,executor,home,1,1,
 'v1/'||company::text||'/'||agent::text||'/','verified_complete',now()-interval '2 days',now()-interval '2 days',
 now()-interval '2 days',now()-interval '2 days',now()-interval '1 day',now()-interval '1 second',now(),now(),'[]','verified',
 now(),2,'{"synthetic":"completion receipt"}',true,current_setting('e.inventory')::jsonb,
 '[{"runtime":null,"item":{"kind":"derived","ref":"synthetic private namespace"}}]','{"inventoryRevision":1,"verified":true,"missingItems":[],"unexpectedItems":[],"witnessOperations":[]}'
 from atum_private.company_private_cos_identity_jobs where membership_incarnation=current_setting('e.pair')::uuid;
insert into atum_private.company_host_erasure_receipts(operation,erasure,computer,incarnation,generation,agent,revision,witness,canonical,receipt)
 values(gen_random_uuid(),current_setting('e.erasure')::uuid,gen_random_uuid(),gen_random_uuid(),1,current_setting('e.cos')::uuid,1,
 '{"private":"witness paths"}','synthetic canonical private paths','{"witnessDigest":"synthetic retained digest"}');
insert into atum_private.agent_runtime(agent,owner) values(current_setting('e.cos')::uuid,current_setting('e.company')::uuid);
select is(pg_temp.err('select pg_temp.erase()'),'account_deletion_private_cos_not_stopped',
 'verified private CoS worker cannot erase a runtime whose desired state is running');
update atum_private.agent_runtime set desired='stopped',state='moving',handover=gen_random_uuid(),target_runtime='controller'
 where agent=current_setting('e.cos')::uuid;
select is(pg_temp.err('select pg_temp.erase()'),'account_deletion_private_cos_not_stopped',
 'private CoS runtime must finish its transition before erasure');
update atum_private.agent_runtime set state='active',handover=null,target_runtime=null where agent=current_setting('e.cos')::uuid;
-- Simulate independently recorded history with a stale terminal intent. S10
-- checks the history itself instead of trusting the terminal flag alone.
insert into atum_private.company_erasure_generations(company,agent,host,generation,host_incarnation,home_ref) values
 (current_setting('e.company')::uuid,current_setting('e.cos')::uuid,'48900000-0000-4000-8000-000000000012',2,
 gen_random_uuid(),'sha256:'||repeat('b',64));
select is(pg_temp.err('select pg_temp.erase()'),'account_deletion_private_cos_incomplete',
 'verified intent missing a recorded private CoS generation fails closed');
update atum_private.company_private_cos_erasure_intents set native_inventory=jsonb_set(
 jsonb_set(native_inventory,'{revision}','2'),'{runtimes}',native_inventory->'runtimes'||jsonb_build_array(
 jsonb_build_object('runtime',jsonb_build_object('hostId','48900000-0000-4000-8000-000000000012',
 'agentId',current_setting('e.cos'),'runtimeGeneration',2),'items',jsonb_build_array(
 jsonb_build_object('kind','home','ref','sha256:'||repeat('b',64))))))
 where erasure_id=current_setting('e.erasure')::uuid;
select is(pg_temp.err('select pg_temp.erase()'),'account_deletion_private_cos_incomplete',
 'inventory covering every generation still needs a matching verified report revision');
update atum_private.company_private_cos_erasure_intents set native_report=jsonb_set(native_report,'{inventoryRevision}','2')
 where erasure_id=current_setting('e.erasure')::uuid;
update atum_private.company_erasure_generations set home_ref=null where agent=current_setting('e.cos')::uuid and generation=2;
select is(pg_temp.err('select pg_temp.erase()'),'account_deletion_private_cos_incomplete',
 'generation without an independently known home fails closed');
update atum_private.company_erasure_generations set home_ref='sha256:'||repeat('b',64)
 where agent=current_setting('e.cos')::uuid and generation=2;
select set_config('e.inventory',(select native_inventory::text from atum_private.company_private_cos_erasure_intents
 where erasure_id=current_setting('e.erasure')::uuid),true);
select is(pg_temp.err('select pg_temp.erase()'),'account_deletion_private_cos_controller_pending',
 'verified worker cannot substitute for controller closeout');
insert into atum_private.cloud_controllers(id) values('48900000-0000-4000-8000-000000000024');
update atum_private.company_private_cos_pairs set state='purged',purged_at=clock_timestamp()
 where membership_incarnation=current_setting('e.pair')::uuid;
insert into atum_private.company_private_cos_purge_receipts(membership_incarnation,company,member,home,erase_epoch,
 retired_at,purge_at,purged_at,controller,account_deletion_request)
 select p.membership_incarnation,p.company,p.member,j.home,3,p.retired_at,p.purge_at,clock_timestamp(),
 '48900000-0000-4000-8000-000000000024',current_setting('e.request')::uuid
 from atum_private.company_private_cos_pairs p join atum_private.company_private_cos_identity_jobs j using(membership_incarnation)
 where p.membership_incarnation=current_setting('e.pair')::uuid;
select is(pg_temp.err('select pg_temp.erase()'),'account_deletion_private_cos_controller_pending',
 'controller receipt with the wrong erase epoch fails closed');
update atum_private.company_private_cos_purge_receipts set erase_epoch=2
 where membership_incarnation=current_setting('e.pair')::uuid;

insert into atum_private.agent_runtime_credentials(digest,agent,generation,computer,incarnation,audience,expires_at)
 values(repeat('8',64),current_setting('e.cos')::uuid,0,gen_random_uuid(),gen_random_uuid(),'owner',now());
insert into atum_private.host_runtime_leases(agent,lease_id,computer,incarnation,generation,expires_at)
 values(current_setting('e.cos')::uuid,gen_random_uuid(),gen_random_uuid(),gen_random_uuid(),0,now());
insert into atum_private.host_alerts(agent,owner,code,since)
 values(current_setting('e.cos')::uuid,current_setting('e.company')::uuid,'synthetic_cos_alert',now());
insert into atum_private.agent_runtime_hosts(computer,incarnation,digest) values
 ('48900000-0000-4000-8000-000000000012',gen_random_uuid(),repeat('7',64));
insert into atum_private.agent_runtime_placement_hosts(computer,capacity,image,home_root,credential_binding)
 values('48900000-0000-4000-8000-000000000012',1,'synthetic-image','/synthetic','synthetic-binding');
insert into atum_private.agent_runtime_placements(agent,owner,computer,disclosure_version)
 values(current_setting('e.cos')::uuid,current_setting('e.company')::uuid,'48900000-0000-4000-8000-000000000012',1);
-- The gateway/host effects above are fixture facts, never performed by this SQL test.
insert into atum_private.shell_connection_receipts(owner,request_key,fingerprint,state,sealed)
 values(current_setting('e.owner')::uuid,'synthetic-receipt','test','completed','synthetic-ciphertext');
insert into atum_private.host_start_receipts(computer,incarnation,owner,agent,request_key,generation,audience,response,expires_at)
 values(gen_random_uuid(),gen_random_uuid(),current_setting('e.owner')::uuid,current_setting('e.agent')::uuid,
 gen_random_uuid(),1,'owner','{"credential":"synthetic"}',clock_timestamp()+interval '1 day');

insert into atum_private.host_runtime_leases(agent,lease_id,computer,incarnation,generation,expires_at)
 values(current_setting('e.agent')::uuid,gen_random_uuid(),gen_random_uuid(),gen_random_uuid(),1,clock_timestamp());
insert into atum_private.host_alerts(agent,owner,code,since) values
 (current_setting('e.agent')::uuid,current_setting('e.owner')::uuid,'synthetic_alert',clock_timestamp());
insert into atum_private.host_alert_deliveries(agent,code,since)
 select agent,code,since from atum_private.host_alerts where agent=current_setting('e.agent')::uuid;
insert into atum_private.host_upgrade_stops(agent,generation,computer,incarnation) values
 (current_setting('e.agent')::uuid,1,gen_random_uuid(),gen_random_uuid());
insert into atum.rate_limits(bucket,window_start,count) values
 ('host-desk:'||current_setting('e.owner')||':agent:read',clock_timestamp(),1),
 ('host-desk:'||current_setting('e.other')||':agent:read',clock_timestamp(),1);
insert into atum_private.hermes_usage_receipts(key_hash,usage_micro_usd,payer,audience_type,audience_scope_id,audit)
 values(repeat('d',64),0,current_setting('e.owner')::uuid,'owner',current_setting('e.owner')::uuid,'{}');
insert into atum_private.account_preferences(owner_principal,revision,snapshot)
 values(current_setting('e.owner')::uuid,1,'{"schema_version":1,"assistants":{}}')
 on conflict(owner_principal) do update set snapshot=excluded.snapshot;
insert into atum_private.matrix_model_destination_state(owner,agent,revision,daily_protons)
 values(current_setting('e.owner')::uuid,current_setting('e.agent')::uuid,1,100)
 on conflict(owner,agent) do update set daily_protons=excluded.daily_protons;
insert into atum_private.google_connections(owner,revision,state) values(current_setting('e.owner')::uuid,0,'disconnected') on conflict(owner) do nothing;
insert into atum_private.cloud_workspace_grants(grant_id,owner_principal,agent_principal,label,state)
 values('48900000-0000-4000-8000-000000000006',current_setting('e.owner')::uuid,
 current_setting('e.agent')::uuid,'/Synthetic private workspace','pending');
insert into atum_private.cloud_workspace_tasks(task_id,grant_id,owner_principal,agent_principal,executor,
 lease_generation,lease_token_hash,state) values('48900000-0000-4000-8000-000000000007',
 '48900000-0000-4000-8000-000000000006',current_setting('e.owner')::uuid,current_setting('e.agent')::uuid,
 gen_random_uuid(),1,repeat('x',43),'open');
insert into atum_private.cloud_workspace_artifacts(task_id,artifact_id,sha256,size)
 values('48900000-0000-4000-8000-000000000007',gen_random_uuid(),repeat('f',64),1);
select is(pg_temp.err('select pg_temp.erase()'),'account_deletion_workspace_unresolved',
 'unresolved external workspace write blocks erasure');
update atum_private.cloud_workspace_tasks set state='abandoned' where task_id='48900000-0000-4000-8000-000000000007';
-- Expired operational logs survive S10 until the separate daily prune job.
insert into atum_private.hermes_key_writes(key_hash,payer,audience_type,audience_scope_id,disabled,created_at)
 values(repeat('d',64),current_setting('e.owner')::uuid,'owner',current_setting('e.owner')::uuid,true,now()-interval '3 days'),
 (repeat('d',64),current_setting('e.owner')::uuid,'owner',current_setting('e.owner')::uuid,true,now());
insert into atum_private.hermes_provision_writes(payer,writes,created_at) values
 (current_setting('e.owner')::uuid,1,now()-interval '3 days'),(current_setting('e.owner')::uuid,1,now()),
 (current_setting('e.other')::uuid,1,now()-interval '3 days');
insert into atum_private.hermes_billing_pages(event,key_hash,day) values
 ('synthetic_old',repeat('d',64),current_date-31),('synthetic_recent',repeat('d',64),current_date);
insert into atum_private.hermes_cap_outbox(key_hash,payer,audience_type,audience_scope_id)
 values(repeat('d',64),current_setting('e.owner')::uuid,'owner',current_setting('e.owner')::uuid)
 on conflict(key_hash) do update set delivered=0;
update atum_private.hermes_usage_keys set retired_at=now()-interval '31 days' where key_hash=repeat('d',64);
-- Harmless runtime bookkeeping also leaves S10's stored shutdown proof valid.
update atum_private.agent_runtime set updated_at=clock_timestamp(),manifest='{"synthetic":"latest metadata"}'
 where agent=current_setting('e.agent')::uuid;
-- This tests the actual FK-ordered eraser, not just its source text.
select is(pg_temp.err($$select atum_private.account_deletion_operator_legacy(
 current_setting('e.request')::uuid,'ops.erasure.test',null,null)$$),
 'account_deletion_legacy_binding_unverified','an empty link lookup does not authorize absence');
set local session authorization account_deletion_verifier;
select atum_private.account_deletion_attest_legacy(current_setting('e.request')::uuid,
 current_setting('e.owner')::uuid,null,null,repeat('f',64));
reset session authorization;
set local session authorization account_deletion_operator;
select atum_private.account_deletion_operator_legacy(current_setting('e.request')::uuid,'ops.erasure.test',null,null);
reset session authorization;
select ok((select s.legacy_checked and s.legacy_user is null and s.legacy_approved_by='account_deletion_operator'
 and b.verified_by='account_deletion_verifier' and b.auth_user is null and b.membership is null
 from atum_private.account_deletion_scopes s join atum_private.account_deletion_legacy_bindings b using(request)
 where s.request=current_setting('e.request')::uuid),'distinct logins approve attested legacy absence');
insert into atum.assistant_avatar_uploads(id,owner_principal,assistant_id,photo_revision,storage_path,content_type)
 values('48900000-0000-4000-8000-000000000025',current_setting('e.owner')::uuid,current_setting('e.assistant')::uuid,1,
 'assistants/principals/'||current_setting('e.owner')||'/avatar.png','image/png');
select is(pg_temp.err('select pg_temp.erase()'),'account_deletion_storage_uploads_unsettled',
 'S10 retains avatar reservations until upload capabilities settle');
update atum.assistant_avatar_uploads set expires_at=clock_timestamp()-interval '10 minutes'
 where id='48900000-0000-4000-8000-000000000025';
insert into storage.objects(id,bucket_id,name)
 values('48900000-0000-4000-8000-000000000026','atum-avatars-v1',
 'assistants/principals/'||current_setting('e.owner')||'/avatar.png');
select is(pg_temp.err('select pg_temp.erase()'),'account_deletion_storage_objects_remaining',
 'S10 retains metadata while the Storage catalog still lists the avatar');
-- Newer Storage schemas guard direct deletes with storage.protect_delete();
-- the Storage API sets this flag for its own delete, which the fixture plays back.
set local storage.allow_delete_query='true';
delete from storage.objects where id='48900000-0000-4000-8000-000000000026';
set local storage.allow_delete_query='false';
select lives_ok('select pg_temp.erase()','S10 erases the deleting owner despite default assistant and frozen export');
select ok(not exists(select 1 from atum.assistant_avatar_uploads where id='48900000-0000-4000-8000-000000000025'),
 'S10 clears the avatar upload record after verified Storage emptiness');
select ok(not exists(select 1 from atum_private.agent_runtime where agent=current_setting('e.cos')::uuid)
 and not exists(select 1 from atum_private.agent_runtime_credentials where agent=current_setting('e.cos')::uuid)
 and not exists(select 1 from atum_private.host_runtime_leases where agent=current_setting('e.cos')::uuid)
 and not exists(select 1 from atum_private.host_alerts where agent=current_setting('e.cos')::uuid)
 and not exists(select 1 from atum_private.agent_runtime_placements where agent=current_setting('e.cos')::uuid),
 'verified company-owned private CoS runtime and restrictive dependents erased');
select ok((select native_inventory is null and native_discoveries='[]'::jsonb and completion_receipt is not null
 and native_report->'verified'='true'::jsonb from atum_private.company_private_cos_erasure_intents
 where erasure_id=current_setting('e.erasure')::uuid),'verified private inventory/discoveries minimised, report and receipt retained');
select ok((select witness='{}'::jsonb and canonical='' and receipt->>'witnessDigest'='synthetic retained digest'
 from atum_private.company_host_erasure_receipts where erasure=current_setting('e.erasure')::uuid),
 'raw host witness/canonical erased, digest receipt retained');
select ok((select jsonb_array_length(private_erasure_proof)=1
 and private_erasure_proof#>>'{0,erasure}'=current_setting('e.erasure')
 and private_erasure_proof#>>'{0,verifiedAt}' is not null
 and length(private_erasure_proof#>>'{0,reportSha256}')=64
 and private_erasure_proof#>>'{0,inventorySha256}'=encode(sha256(convert_to(
 current_setting('e.inventory')::jsonb::text,'UTF8')),'hex')
 from atum_private.account_deletion_scopes where request=current_setting('e.request')::uuid),
 'private erasure proof retains the exact pre-minimisation inventory digest');
select ok(not exists(select 1 from atum_private.agent_runtime where owner=current_setting('e.owner')::uuid),
 'personal runtime erased');
select ok(not exists(select 1 from atum_private.agent_runtime_credentials where agent=current_setting('e.agent')::uuid)
 and not exists(select 1 from atum_private.host_alert_deliveries where agent=current_setting('e.agent')::uuid),
 'runtime credential child deleted and alert delivery cascaded');
select ok(not exists(select 1 from atum_private.host_runtime_leases where agent=current_setting('e.agent')::uuid)
 and not exists(select 1 from atum_private.host_upgrade_stops where agent=current_setting('e.agent')::uuid),
 'restrictive lease child erased and upgrade stop cascades');
select ok(not exists(select 1 from atum_private.host_start_receipts where owner=current_setting('e.owner')::uuid)
 and not exists(select 1 from atum_private.shell_connection_receipts where owner=current_setting('e.owner')::uuid),
 'process credential replay and Shell ciphertext erased');
select ok(not exists(select 1 from atum_private.agent_management_proposals where owner=current_setting('e.owner')::uuid)
 and not exists(select 1 from atum_private.agent_management_actions where owner=current_setting('e.owner')::uuid)
 and not exists(select 1 from atum_private.agent_management_log where owner=current_setting('e.owner')::uuid)
 and not exists(select 1 from atum_private.agent_management_origins where owner=current_setting('e.owner')::uuid),
 'personal management intent/action/log/origin erased in FK order');
select ok(not exists(select 1 from atum_private.cloud_workspace_artifacts where task_id='48900000-0000-4000-8000-000000000007')
 and not exists(select 1 from atum_private.cloud_workspace_tasks where owner_principal=current_setting('e.owner')::uuid)
 and not exists(select 1 from atum_private.cloud_workspace_grants where owner_principal=current_setting('e.owner')::uuid),
 'workspace artifacts/tasks/grants erased in restrictive FK order after reconciliation');
select ok(not exists(select 1 from atum_private.account_preferences where owner_principal=current_setting('e.owner')::uuid)
 and not exists(select 1 from atum_private.matrix_model_destination_state where owner=current_setting('e.owner')::uuid)
 and not exists(select 1 from atum_private.google_connections where owner=current_setting('e.owner')::uuid),
 'principal preferences, model destination and post-S7 Google rows erased');
select ok(not exists(select 1 from atum_private.agent_job_arms where owner=current_setting('e.owner')::uuid),
 'restrictive arm/definition dependency erased');
select ok(not exists(select 1 from atum_private.agent_management_tools where assistant_id=current_setting('e.assistant')::uuid),
 'assistant tool settings erased');
select ok(not exists(select 1 from atum_private.agent_jobs where owner=current_setting('e.owner')::uuid)
 and not exists(select 1 from atum_private.agent_job_definitions where job_id=current_setting('e.job'))
 and not exists(select 1 from atum_private.agent_routines where owner=current_setting('e.owner')::uuid),
 'job copies/definitions erased before routine projection delete');
select ok(not exists(select 1 from atum_private.agent_management_proposals where id='48900000-0000-4000-8000-000000000009')
 and (select count(*)=2 from atum_private.agent_management_proposals where id in
 ('48900000-0000-4000-8000-000000000010','48900000-0000-4000-8000-000000000011')),
 'requester-private company proposal erased; shared and other-requester proposals retained');
select is((select count(*)::int from atum_private.agent_management_proposals where id in
 ('48900000-0000-4000-8000-000000000013','48900000-0000-4000-8000-000000000014')),2,
 'consumed and log-linked requester-private company proposals survive completed S10');
select ok(exists(select 1 from atum_private.agent_management_actions where proposal_id='48900000-0000-4000-8000-000000000013')
 and exists(select 1 from atum_private.agent_management_log where id='48900000-0000-4000-8000-000000000015')
 and (select count(*)=1 from atum_private.agent_management_origins where proposal_id in
 ('48900000-0000-4000-8000-000000000013','48900000-0000-4000-8000-000000000014')),
 'other-owner action, log and company origins stay with retained proposals');
select is(pg_temp.err($$update atum_private.agent_management_proposals set intent='{}'
 where id='48900000-0000-4000-8000-000000000013'$$),'management_immutable',
 'retained requester-private company content remains immutable after S10');

select is((select management_counts->>'proposalsRetained' from atum_private.account_deletion_scopes
 where request=current_setting('e.request')::uuid),'2','S10 records the count of retained company proposals');

select ok((select operation='{"kind":"synthetic_financial_evidence","receipt":"retained"}'::jsonb
 from atum_private.hermes_consumer_holds where hold=current_setting('e.hold')::uuid),
 'consumer hold operation survives unchanged as financial evidence');
select ok((select status='retired' and not is_default and display_name='Deleted assistant' and avatar_url is null and title is null
 from atum.assistants where id=current_setting('e.assistant')::uuid),'default assistant retained only as retired opaque identity');
select ok((select not renewal_enabled from atum_private.agent_hire_seats
 where assistant_id=current_setting('e.assistant')::uuid),'financial hire seat survives with renewal disabled');
select ok((select sealed_key is null and state->'final'='true'::jsonb from atum_private.hermes_usage_keys where key_hash=repeat('d',64)),
 'final disabled billing parent retained, ciphertext removed');
select is((select count(*)::int from atum_private.hermes_usage_receipts where key_hash=repeat('d',64)),1,
 'usage receipt retained');
select ok(exists(select 1 from ledger.holds where id=current_setting('e.hold')::uuid and state='released'),
 'resolved financial evidence retained');
select ok(not exists(select 1 from atum.rate_limits where bucket like 'host-desk:'||current_setting('e.owner')||':%')
 and exists(select 1 from atum.rate_limits where bucket like 'host-desk:'||current_setting('e.other')||':%'),
 'rate limit erases exact owner prefix only');
select is((select count(*)::int from atum_private.agent_runtime where agent in
 (current_setting('e.other_agent')::uuid,'48900000-0000-4000-8000-000000000002'::uuid)),2,
 'other human and company runtime survive');
select ok(exists(select 1 from atum_private.agent_management_log where id='48900000-0000-4000-8000-000000000005'),
 'shared company history survives even when person is departing human');
-- A matching personal row would be deletable if the context leaked. The shared
-- company row alone cannot detect that failure, because its owner never matched.
insert into atum_private.agent_management_log(id,owner,person,operation) values
 ('48900000-0000-4000-8000-000000000013',current_setting('e.owner')::uuid,current_setting('e.owner')::uuid,'settings');
select is(pg_temp.err($$delete from atum_private.agent_management_log where id='48900000-0000-4000-8000-000000000013'$$),
 'management_immutable','matching personal row remains immutable after eraser returns');
select ok(not exists(select 1 from atum_private.account_deletion_erasure_context),'no erasure capability persists');
select ok((select cardinality(agents)=0 and cardinality(assistants)=0 and cardinality(jobs)=0
 and shutdown_bindings is null and management_counts->>'proposals'='2'
 from atum_private.account_deletion_scopes where request=current_setting('e.request')::uuid),
 'scope associations minimised, only content-free proof remains');
select is((select count(*)::int from atum_private.hermes_billing_pages where key_hash=repeat('d',64)),2,
 'S10 does not run global billing maintenance');
select lives_ok('select atum_private.account_deletion_prune_billing()','daily billing prune runs independently of S10');
select is((select count(*)::int from atum_private.hermes_key_writes where key_hash=repeat('d',64)),1,
 'daily prune removes expired key writes and keeps recent write budget');
select ok((select count(*)=1 from atum_private.hermes_provision_writes where payer=current_setting('e.owner')::uuid)
 and exists(select 1 from atum_private.hermes_provision_writes where payer=current_setting('e.other')::uuid),
 'daily prune bounds deleting payer provision writes while preserving active payer history');
select is((select count(*)::int from atum_private.hermes_billing_pages where key_hash=repeat('d',64)),1,
 'daily prune keeps the thirty-day billing page window');
select ok(exists(select 1 from atum_private.hermes_cap_outbox where key_hash=repeat('d',64)),
 'daily prune preserves a pending retired-key outbox');
update atum_private.hermes_cap_outbox set delivered=revision where key_hash=repeat('d',64);
select atum_private.account_deletion_prune_billing();
select ok(not exists(select 1 from atum_private.hermes_cap_outbox where key_hash=repeat('d',64))
 and exists(select 1 from atum_private.hermes_usage_receipts where key_hash=repeat('d',64))
 and exists(select 1 from atum_private.hermes_gateway_refills where request_id='erasure489-refill'),
 'daily prune removes reconciled outbox after readback window and preserves financial receipts');
select ok((select bool_and(not has_function_privilege(r,f,'execute')) from
 unnest(array['anon','authenticated','service_role','ledger_service','atum_drive_ingress']) r,
 unnest(array['atum_private.account_deletion_operator_prepare(uuid,text)',
 'atum_private.account_deletion_operator_shutdown(uuid,text,jsonb,jsonb)',
 'atum_private.account_deletion_operator_retire(uuid,text)',
 'atum_private.account_deletion_operator_home_erase(uuid,text,uuid,jsonb)',
 'atum_private.account_deletion_erasing(uuid)']) f),'all operator cleanup paths deny application roles');
select is((select state from atum.principals where id=current_setting('e.owner')::uuid),
 'deleted','final step commits the D1 principal tombstone');
select is(atum.account_deletion_progress(current_setting('e.request')::uuid)->>'state','completed',
 'old receipt shows completion');
select is(pg_temp.err($$select atum.matrix_resolve_principal('https://erasure.test','ERASE489')$$),
 'matrix_denied','erased identity cannot reprovision a fresh principal');
select ok(exists(select 1 from atum_private.account_deletion_handle_holds
 where request=current_setting('e.request')::uuid and release_after>clock_timestamp()+interval '29 days'),
 'the handle is quarantined for 30 days');
set constraints all immediate;
select * from finish();
rollback;
