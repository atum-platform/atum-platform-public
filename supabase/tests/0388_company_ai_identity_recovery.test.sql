begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();

select ok(has_function_privilege('service_role',
    'atum.company_ai_identity_recovery_plan(text,uuid,uuid,uuid,uuid,text)','execute')
  and has_function_privilege('service_role',
    'atum.company_ai_identity_recover(text,uuid,uuid,uuid,uuid,text)','execute')
  and has_function_privilege('ledger_operator',
    'atum.company_ai_identity_recovery_plan(text,uuid,uuid,uuid,uuid,text)','execute')
  and has_function_privilege('ledger_operator',
    'atum.company_ai_identity_recover(text,uuid,uuid,uuid,uuid,text)','execute'),
  'only the service/operator surface receives the recovery RPCs');
select ok(not has_function_privilege('authenticated',
    'atum.company_ai_identity_recover(text,uuid,uuid,uuid,uuid,text)','execute')
  and not has_function_privilege('anon',
    'atum.company_ai_identity_recovery_plan(text,uuid,uuid,uuid,uuid,text)','execute'),
  'ordinary API roles cannot plan or apply identity recovery');

-- Seed a real 0321 identity graph. The test never relies on an empty-table
-- migration result: company, owner, Matrix identity, executor, enrollment,
-- home, custody, channel membership, revoked operation and stale lease all
-- exist before recovery is admitted.
select set_config('r388.issuer','https://company-ai-recovery.invalid/'||gen_random_uuid(),true);
select set_config('r388.owner_subject','owner'||replace(gen_random_uuid()::text,'-',''),true);
select set_config('r388.owner',atum.matrix_resolve_principal(
  current_setting('r388.issuer'),current_setting('r388.owner_subject'))->>'principal',true);
select set_config('r388.tmp',atum.matrix_human_user_record(current_setting('r388.owner')::uuid,
  current_setting('r388.issuer'),current_setting('r388.owner_subject'),'@recovery-owner:matrix.invalid')::text,true);
select set_config('r388.company',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values(current_setting('r388.company')::uuid,'organization');
insert into atum_private.company_workspaces(principal,issuer,display_name,created_by,owner)
  values(current_setting('r388.company')::uuid,current_setting('r388.issuer'),'Recovery TAP',
    current_setting('r388.owner')::uuid,current_setting('r388.owner')::uuid);
insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at,admission_epoch)
  values(current_setting('r388.company')::uuid,current_setting('r388.owner')::uuid,'admin','active',
    current_setting('r388.owner')::uuid,clock_timestamp(),1);
select set_config('r388.controller',gen_random_uuid()::text,true);
insert into atum_private.cloud_controllers(id) values(current_setting('r388.controller')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
  values(current_setting('r388.controller')::uuid,repeat('8',64));
select set_config('r388.work',atum.company_ai_assignment_work(
  current_setting('r388.controller')::uuid,repeat('8',64),null)::text,true);
select set_config('r388.agent',current_setting('r388.work')::jsonb#>>'{_identityWork,0,agentPrincipal}',true);
select set_config('r388.executor',current_setting('r388.work')::jsonb#>>'{_identityWork,0,executorId}',true);
select set_config('r388.bound',atum.company_ai_identity_bound(
  current_setting('r388.controller')::uuid,repeat('8',64),current_setting('r388.company')::uuid,
  current_setting('r388.agent')::uuid,current_setting('r388.executor')::uuid,current_setting('r388.issuer'),
  'RECOVERYMAS','@recovery-cos:matrix.invalid')::text,true);
select set_config('r388.channel',gen_random_uuid()::text,true);
insert into atum_private.company_channels(id,company,display_name,state,created_by)
  values(current_setting('r388.channel')::uuid,current_setting('r388.company')::uuid,'Recovery channel','active',
    current_setting('r388.owner')::uuid);
insert into atum_private.company_ai_custody(
  executor,assignment_epoch,home_epoch,store_generation,generation,sealed_ciphertext)
  values(current_setting('r388.executor')::uuid,1,1,1,1,'retained-recovery-custody');
select set_config('r388.failed_operation',gen_random_uuid()::text,true);
insert into atum_private.company_ai_session_operations(
  operation,executor,action,assignment_epoch,home_epoch,store_generation,state,session_id,updated_at)
  values(current_setting('r388.failed_operation')::uuid,current_setting('r388.executor')::uuid,
    'rotate',1,1,1,'revoked','RECOVERYOLDSESSION',clock_timestamp());
update atum.matrix_executors set state='revoked',session_id='RECOVERYOLDSESSION',expires_at=null
  where id=current_setting('r388.executor')::uuid;
update atum_private.cloud_enrollments set state='revoked',trust='recovery_needed'
  where executor=current_setting('r388.executor')::uuid;
update atum_private.company_ai_agents set state='attention'
  where company=current_setting('r388.company')::uuid;
select set_config('r388.device',(select device from atum.matrix_executors
  where id=current_setting('r388.executor')::uuid),true);
select set_config('r388.home',(select home_id::text from atum_private.agent_home_placements
  where agent_principal=current_setting('r388.agent')::uuid),true);

-- Ordinary owner fencing must never reinterpret attention as a recoverable
-- owner toggle. It keeps the exact identity and provider-recovery evidence.
select set_config('r388.off',gen_random_uuid()::text,true);
select is(atum.company_ai_configure(current_setting('r388.owner')::uuid,current_setting('r388.company')::uuid,
  jsonb_build_object('schemaVersion',1,'requestId',current_setting('r388.off')::uuid,
    'expectedRevision',1,'enabled',false))->>'state','paused',
  'owner Off hides an attention identity as paused without clearing stored attention');
select is((select state from atum_private.company_ai_agents
  where company=current_setting('r388.company')::uuid),'attention',
  'owner Off preserves stored attention');
select is((select state||'/'||trust from atum_private.cloud_enrollments
  where executor=current_setting('r388.executor')::uuid),'revoked/recovery_needed',
  'owner Off preserves revoked recovery evidence');
select set_config('r388.on',gen_random_uuid()::text,true);
select is(atum.company_ai_configure(current_setting('r388.owner')::uuid,current_setting('r388.company')::uuid,
  jsonb_build_object('schemaVersion',1,'requestId',current_setting('r388.on')::uuid,
    'expectedRevision',2,'enabled',true))->>'state','attention',
  'owner On still exposes attention instead of silently provisioning');
select is((select state from atum_private.company_ai_agents
  where company=current_setting('r388.company')::uuid),'attention',
  'owner Off/On preserves the stored terminal state');

select set_config('r388.request',gen_random_uuid()::text,true);
select set_config('r388.epoch',(select assignment_epoch::text from atum_private.company_ai_agents
  where company=current_setting('r388.company')::uuid),true);

update atum_private.company_ai_agents set state='preparing'
  where company=current_setting('r388.company')::uuid;
select throws_ok(format('select atum.company_ai_identity_recover(%L,%L,%L,%L,%L,%L)',
  'op:minh',current_setting('r388.request'),current_setting('r388.company'),current_setting('r388.agent'),
  current_setting('r388.executor'),'owner report 2026-11-02'),
  'PT409','company_ai_recovery_wrong_state','recovery refuses a non-attention agent');
select is(atum.company_ai_identity_recovery_plan(
  'op:minh',current_setting('r388.request')::uuid,current_setting('r388.company')::uuid,
  current_setting('r388.agent')::uuid,current_setting('r388.executor')::uuid,
  'owner report 2026-11-02')#>>'{state}', 'refused',
  'dry-run reports wrong-state preconditions without exposing provider recovery fields');
select is(atum.company_ai_identity_recovery_plan(
  'op:minh',current_setting('r388.request')::uuid,current_setting('r388.company')::uuid,
  current_setting('r388.agent')::uuid,current_setting('r388.executor')::uuid,
  'owner report 2026-11-02')->'_sessionId','null'::jsonb,
  'a refused plan withholds the old provider session identifier');
update atum_private.company_ai_agents set state='attention'
  where company=current_setting('r388.company')::uuid;

insert into atum_private.company_ai_leases(
  executor,assignment_epoch,home_epoch,holder,token,generation,acquired_at,expires_at)
  values(current_setting('r388.executor')::uuid,current_setting('r388.epoch')::bigint,1,gen_random_uuid(),
    repeat('L',64),99,clock_timestamp(),clock_timestamp()+interval '1 minute');
select throws_ok(format('select atum.company_ai_identity_recover(%L,%L,%L,%L,%L,%L)',
  'op:minh',current_setting('r388.request'),current_setting('r388.company'),current_setting('r388.agent'),
  current_setting('r388.executor'),'owner report 2026-11-02'),
  'PT409','company_ai_recovery_live_lease','recovery refuses an active holder');
update atum_private.company_ai_leases set acquired_at=clock_timestamp()-interval '2 minutes',
  expires_at=clock_timestamp()-interval '1 minute' where executor=current_setting('r388.executor')::uuid;

select set_config('r388.pending',gen_random_uuid()::text,true);
insert into atum_private.company_ai_session_operations(
  operation,executor,action,assignment_epoch,home_epoch,store_generation,state)
  values(current_setting('r388.pending')::uuid,current_setting('r388.executor')::uuid,'create',
    current_setting('r388.epoch')::bigint,1,1,'pending');
select throws_ok(format('select atum.company_ai_identity_recover(%L,%L,%L,%L,%L,%L)',
  'op:minh',current_setting('r388.request'),current_setting('r388.company'),current_setting('r388.agent'),
  current_setting('r388.executor'),'owner report 2026-11-02'),
  'PT409','company_ai_recovery_session_unresolved','recovery refuses pending or uncertain provider work');
delete from atum_private.company_ai_session_operations where operation=current_setting('r388.pending')::uuid;

select set_config('r388.plan',atum.company_ai_identity_recovery_plan(
  'op:minh',current_setting('r388.request')::uuid,current_setting('r388.company')::uuid,
  current_setting('r388.agent')::uuid,current_setting('r388.executor')::uuid,
  'owner report 2026-11-02')::text,true);
select is(current_setting('r388.plan')::jsonb->>'state','eligible',
  'the operator preflight observes the exact revoked seeded graph');
select is(current_setting('r388.plan')::jsonb#>>'{preconditions,leaseState}','expired',
  'dry-run distinguishes a stale lease that recovery will delete');
select is(current_setting('r388.plan')::jsonb->>'_sessionId','RECOVERYOLDSESSION',
  'the service-only adapter receives the exact provider session to verify');

select set_config('r388.result',atum.company_ai_identity_recover(
  'op:minh',current_setting('r388.request')::uuid,current_setting('r388.company')::uuid,
  current_setting('r388.agent')::uuid,current_setting('r388.executor')::uuid,
  'owner report 2026-11-02')::text,true);
select is((current_setting('r388.result')::jsonb->>'assignmentEpoch')::bigint,
  current_setting('r388.epoch')::bigint+1,'recovery advances the assignment fence exactly once');
select is((current_setting('r388.result')::jsonb->>'leaseGeneration')::bigint,
  (select generation from atum_private.cloud_lease_generations where agent=current_setting('r388.agent')::uuid),
  'recovery returns the advanced lease generation');
select ok((select generation from atum_private.cloud_lease_generations
    where agent=current_setting('r388.agent')::uuid)>1,
  'recovery advances the existing lease-generation fence');
select is((select count(*)::text from atum_private.company_ai_leases
  where executor=current_setting('r388.executor')::uuid),'0','the expired lease row is removed');
select is((select state||':'||coalesce(session_id,'none')||':'||coalesce(expires_at::text,'none')
  from atum.matrix_executors where id=current_setting('r388.executor')::uuid),
  'creating:none:none','only the revoked session reference/expiry are cleared for reprovisioning');
select is((select state||'/'||trust from atum_private.cloud_enrollments
  where executor=current_setting('r388.executor')::uuid),'provisioning/pending',
  'the existing enrollment returns to the reviewed create/trust path');
select is((select state from atum_private.company_ai_agents
  where company=current_setting('r388.company')::uuid),'preparing',
  'the existing agent returns to preparing');
select is((select assignment_epoch from atum_private.company_ai_channel_memberships
  where company=current_setting('r388.company')::uuid and channel=current_setting('r388.channel')::uuid),
  (current_setting('r388.result')::jsonb->>'assignmentEpoch')::bigint,
  'channel membership authority follows the new assignment epoch');
select is((select device from atum.matrix_executors where id=current_setting('r388.executor')::uuid),
  current_setting('r388.device'),'recovery retains the Matrix device');
select is((select matrix_user from atum.matrix_agents where principal=current_setting('r388.agent')::uuid),
  '@recovery-cos:matrix.invalid','recovery retains the Matrix user and agent');
select is((select home_id::text from atum_private.agent_home_placements
  where agent_principal=current_setting('r388.agent')::uuid),current_setting('r388.home'),
  'recovery retains the home identity');
select is((select count(*)::text from atum_private.company_ai_custody
  where executor=current_setting('r388.executor')::uuid),'1','recovery retains custody lineage');
select is((select recovery_request::text from atum_private.company_ai_session_operations
  where operation=current_setting('r388.failed_operation')::uuid),current_setting('r388.request'),
  'the revoked operation stores the durable recovery receipt');

select throws_ok(format('select atum.company_ai_controller(%L,%L,%L,%L,%L)',
  current_setting('r388.controller'),repeat('8',64),current_setting('r388.executor'),'lease',
  jsonb_build_object('schemaVersion',1,'operation','acquire','assignmentEpoch',current_setting('r388.epoch')::bigint,
    'homeEpoch',1,'holderId',gen_random_uuid())::text),
  'P0001','matrix_denied','the old assignment epoch is fenced after recovery');

-- The repaired identity must reach computed ready through the unchanged 0321
-- controller path, exactly as the runtime drives it: lease at the new epoch,
-- session create, commit, then custody publication at the new epoch.
select set_config('r388.new_epoch',current_setting('r388.result')::jsonb->>'assignmentEpoch',true);
select set_config('r388.holder',gen_random_uuid()::text,true);
select is(atum_private.company_ai_binding_private((select a from atum_private.company_ai_agents a
    where a.company=current_setting('r388.company')::uuid))#>>'{binding,sessionState}','creating',
  'the work binding offers the recovered executor to the create path (runtime does not skip it)');
select set_config('r388.lease',atum.company_ai_controller(
  current_setting('r388.controller')::uuid,repeat('8',64),current_setting('r388.executor')::uuid,'lease',
  jsonb_build_object('schemaVersion',1,'operation','acquire','assignmentEpoch',current_setting('r388.new_epoch')::bigint,
    'homeEpoch',1,'holderId',current_setting('r388.holder')::uuid))::text,true);
select is(current_setting('r388.lease')::jsonb->>'state','held','the new assignment epoch can take the lease');
select set_config('r388.begin',atum.company_ai_controller(
  current_setting('r388.controller')::uuid,repeat('8',64),current_setting('r388.executor')::uuid,'session_begin',
  jsonb_build_object('schemaVersion',1,'operation','create','assignmentEpoch',current_setting('r388.new_epoch')::bigint,
    'homeEpoch',1,'holderId',current_setting('r388.holder')::uuid,
    'leaseToken',current_setting('r388.lease')::jsonb->>'leaseToken','storeGeneration',1))::text,true);
select is(current_setting('r388.begin')::jsonb->>'providerAllowed','true',
  'the recovered executor is admitted to exactly one provider session create');
select is(atum.company_ai_controller(
  current_setting('r388.controller')::uuid,repeat('8',64),current_setting('r388.executor')::uuid,'session_commit',
  jsonb_build_object('operationId',current_setting('r388.begin')::jsonb->>'operationId','sessionId','RECOVERYNEWSESSION',
    'expiresAt',(clock_timestamp()+interval '50 minutes')::text,
    'assignmentEpoch',current_setting('r388.new_epoch')::bigint,'homeEpoch',1,'storeGeneration',1,
    'holderId',current_setting('r388.holder')::uuid,
    'leaseToken',current_setting('r388.lease')::jsonb->>'leaseToken'))->>'committed','true',
  'the new provider session commits');
select is(atum.company_ai_controller(
  current_setting('r388.controller')::uuid,repeat('8',64),current_setting('r388.executor')::uuid,'custody',
  jsonb_build_object('schemaVersion',1,'operation','put','assignmentEpoch',current_setting('r388.new_epoch')::bigint,
    'homeEpoch',1,'holderId',current_setting('r388.holder')::uuid,
    'leaseToken',current_setting('r388.lease')::jsonb->>'leaseToken','storeGeneration',1,
    'expectedGeneration',0,'sealedCiphertext','recovered-custody'))->>'state','published',
  'custody publishes at the new assignment epoch');
select is((select atum_private.company_ai_current_state(a)||'/'||a.state
    from atum_private.company_ai_agents a where a.company=current_setting('r388.company')::uuid),'ready/ready',
  'the recovered Chief of Staff is computed and stored ready');
select is((select state||'/'||trust from atum_private.cloud_enrollments
  where executor=current_setting('r388.executor')::uuid),'active/trusted','the enrollment is trusted again');
select is((select count(*)::text from atum_private.company_ai_custody
  where executor=current_setting('r388.executor')::uuid),'2',
  'the pre-recovery custody row is retained beside the new epoch row');

select is(atum.company_ai_identity_recover(
  'op:minh',current_setting('r388.request')::uuid,current_setting('r388.company')::uuid,
  current_setting('r388.agent')::uuid,current_setting('r388.executor')::uuid,
  'owner report 2026-11-02')->>'replayed','true',
  'an exact operator request replays after the state has advanced');
select is((select count(*)::text from atum_private.company_ai_session_operations
  where recovery_request=current_setting('r388.request')::uuid),'1',
  'request replay creates no second receipt');
select throws_ok(format('select atum.company_ai_identity_recover(%L,%L,%L,%L,%L,%L)',
  'op:minh',current_setting('r388.request'),current_setting('r388.company'),current_setting('r388.agent'),
  current_setting('r388.executor'),'different reason'),
  'PT409','company_ai_recovery_request_conflict','one request UUID cannot authorize different evidence');
select is(atum.company_ai_identity_recovery_plan(
  'op:minh',current_setting('r388.request')::uuid,current_setting('r388.company')::uuid,
  current_setting('r388.agent')::uuid,current_setting('r388.executor')::uuid,
  'owner report 2026-11-02')->>'state','replayed',
  'dry-run reports a durable exact replay after recovery');

select * from finish();
rollback;
