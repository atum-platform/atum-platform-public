begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

-- This is intentionally an actual controller path, not a schema-only fixture.  It
-- composes 0159 with CM's 0158 reservation in one database transaction.
insert into atum.cloud_trial_offers(version, disclosure_version, enabled, model_alias, model_micro_protons, compute_seconds, concurrent_tasks)
  values(159, 1, true, 'default', 3000, 120, 1);
insert into atum_private.cloud_disclosures(kind,version,active) values('cloud',1,true);
insert into atum_private.cloud_controllers(id,active,capacity) values('15900000-0000-4000-8000-000000000001',true,2);
insert into atum_private.cloud_controller_credentials(controller,digest) values
  ('15900000-0000-4000-8000-000000000001',encode(extensions.digest('controller-token','sha256'),'hex'));
insert into atum_private.cloud_runtime_revisions(revision,capabilities,definition_revision,active) values
  ('64d4840438','["browser","files","models","shell"]',7,true);
insert into atum_private.cloud_dispatch_policy(model_ceiling_micro_protons,compute_seconds,aliases) values(600,60,'["default"]');

select set_config('test.owner',(atum.matrix_resolve_principal('https://authority.test/','owner')->>'principal'),true);
select ledger.grant_promo(current_setting('test.owner')::uuid,1000000000000,
  'test-wallet','test-wallet:0159');
select set_config('test.agent',atum.matrix_assign_agent(current_setting('test.owner')::uuid,
  'https://authority.test/','agent-owner','@agent:authority.test')::text,true);
create temporary table offline_agent_begin on commit drop as select atum.matrix_agent_create_begin(
  current_setting('test.owner')::uuid,'15900000-0000-4000-8000-000000000002','Offline Agent') r;
select set_config('test.agent2',(select atum.matrix_agent_create_finish(current_setting('test.owner')::uuid,
  '15900000-0000-4000-8000-000000000002','https://authority.test/','agent-offline',
  '@'||(r->>'username')||':authority.test')->'agent'->>'principal' from offline_agent_begin),true);
select set_config('test.controller','15900000-0000-4000-8000-000000000001',true);
select set_config('test.digest',encode(extensions.digest('controller-token','sha256'),'hex'),true);
select set_config('test.request','15900000-0000-4000-8000-000000000010',true);

select is(atum.cloud_trial_decide(current_setting('test.owner')::uuid,'15900000-0000-4000-8000-000000000011','accept',159,1)->'trial'->>'status',
  'active','an old client receives the wallet-backed compatibility answer');
create temporary table enrollment on commit drop as
  select atum.cloud_enrollment_create(current_setting('test.owner')::uuid,jsonb_build_object(
    'requestId',current_setting('test.request'),'kind','cloud','agentPrincipal',current_setting('test.agent'),
    'ownerDevice','OWNER-ONE','disclosureVersion',1)) r;
select is((select r->'enrollment'->>'state' from enrollment),'provisioning','enrollment is created only for an entitled owner');
select set_config('test.enrollment',(select r->'enrollment'->>'enrollmentId' from enrollment),true);
select set_config('test.executor',(select r->'enrollment'->>'executorId' from enrollment),true);
select throws_ok($$select atum.cloud_enrollment_create(current_setting('test.owner')::uuid,jsonb_build_object(
  'requestId',current_setting('test.request'),'kind','cloud','agentPrincipal',current_setting('test.agent'),
  'ownerDevice','OTHER-DEVICE','disclosureVersion',1))$$,'P0001','matrix_conflict','changed enrollment replay is refused');

-- A cancel before the create fence has no MAS side effect to reconcile. An
-- attempted create with no response is deliberately a different lifecycle.
create temporary table early_cancel on commit drop as
  select atum.cloud_enrollment_create(current_setting('test.owner')::uuid,jsonb_build_object(
    'requestId','15900000-0000-4000-8000-000000000013','kind','cloud','agentPrincipal',current_setting('test.agent2'),
    'ownerDevice','OWNER-TWO','disclosureVersion',1)) r;
select is(atum.cloud_enrollment_revoke(current_setting('test.owner')::uuid,
  (select (r->'enrollment'->>'enrollmentId')::uuid from early_cancel))->'enrollment'->>'state','revoked',
  'never-attempted MAS create cancels directly to revoked');
select is((select state from atum.matrix_executors where id=(select (r->'enrollment'->>'executorId')::uuid from early_cancel)),
  'revoked','never-attempted executor is terminal too');
select is(atum.cloud_enrollment_revoke(current_setting('test.owner')::uuid,
  (select (r->'enrollment'->>'enrollmentId')::uuid from early_cancel))->'enrollment'->>'state','revoked',
  'never-attempted cancellation is idempotent');
select throws_ok($$select atum.cloud_controller_session_begin(current_setting('test.controller')::uuid,
  (select (r->'enrollment'->>'executorId')::uuid from early_cancel),current_setting('test.digest'),'create')$$,
  'P0001','matrix_denied','cancellation before begin cannot issue a later MAS create');
create temporary table unknown_cancel on commit drop as
  select atum.cloud_enrollment_create(current_setting('test.owner')::uuid,jsonb_build_object(
    'requestId','15900000-0000-4000-8000-000000000014','kind','cloud','agentPrincipal',current_setting('test.agent2'),
    'ownerDevice','OWNER-TWO','disclosureVersion',1)) r;
create temporary table unknown_cancel_begin on commit drop as
  select atum.cloud_controller_session_begin(current_setting('test.controller')::uuid,
    (select (r->'enrollment'->>'executorId')::uuid from unknown_cancel),current_setting('test.digest'),'create') r;
select is(atum.cloud_enrollment_revoke(current_setting('test.owner')::uuid,
  (select (r->'enrollment'->>'enrollmentId')::uuid from unknown_cancel))->'enrollment'->>'state','revoking',
  'unknown attempted MAS create remains pending reconciliation');
select throws_ok($$select atum.cloud_enrollment_revoked(current_setting('test.owner')::uuid,
  (select (r->'enrollment'->>'enrollmentId')::uuid from unknown_cancel),null)$$,
  'P0001','matrix_denied','a null session cannot falsely confirm an unknown create was revoked');

create temporary table begin_session on commit drop as
  select atum.cloud_controller_session_begin(current_setting('test.controller')::uuid,current_setting('test.executor')::uuid,
    current_setting('test.digest'),'create') r;
select is((select r->>'action' from begin_session),'create','controller begins the bound cloud MAS session');
select is(atum.cloud_controller_mas_binding(current_setting('test.controller')::uuid,current_setting('test.executor')::uuid,current_setting('test.digest'))->>'agentPrincipal',
  current_setting('test.agent'),'controller binding derives the exact agent MAS identity from enrollment');
select throws_ok($$select atum.cloud_controller_session_begin(current_setting('test.controller')::uuid,current_setting('test.executor')::uuid,current_setting('test.digest'),'create')$$,
  'P0001','matrix_pending','a restarted create is pending reconciliation and never emits another MAS create');
select ok(atum.cloud_controller_session_finish(current_setting('test.controller')::uuid,current_setting('test.executor')::uuid,
  current_setting('test.digest'),(select (r->>'operationId')::uuid from begin_session),'Session159',clock_timestamp()+interval '30 minutes'),
  'controller finishes the exact session operation');
create temporary table abandon_enrollment on commit drop as
  select atum.cloud_enrollment_create(current_setting('test.owner')::uuid,jsonb_build_object(
    'requestId','15900000-0000-4000-8000-000000000012','kind','cloud','agentPrincipal',current_setting('test.agent2'),
    'ownerDevice','OWNER-TWO','disclosureVersion',1)) r;
select set_config('test.abandon_enrollment',(select r->'enrollment'->>'enrollmentId' from abandon_enrollment),true);
select set_config('test.abandon_executor',(select r->'enrollment'->>'executorId' from abandon_enrollment),true);
create temporary table abandon_begin on commit drop as
  select atum.cloud_controller_session_begin(current_setting('test.controller')::uuid,current_setting('test.abandon_executor')::uuid,
    current_setting('test.digest'),'create') r;
select ok(atum.cloud_controller_session_abandon(current_setting('test.controller')::uuid,current_setting('test.abandon_executor')::uuid,
  current_setting('test.digest'),(select (r->>'operationId')::uuid from abandon_begin),'Known159',null),
  'known session withdrawal accepts a missing expiry only to revoke authority');
select is(atum.cloud_controller_session_finish(current_setting('test.controller')::uuid,current_setting('test.abandon_executor')::uuid,
  current_setting('test.digest'),(select (r->>'operationId')::uuid from abandon_begin),'Known159',clock_timestamp()+interval '30 minutes'),false,
  'a later session finish cannot reactivate a withdrawn known session');
select is((select state from atum_private.cloud_enrollments where id=current_setting('test.abandon_enrollment')::uuid),'revoking',
  'known session withdrawal leaves the enrollment revoking');
select is((select state from atum.matrix_executors where id=current_setting('test.abandon_executor')::uuid),'revoking',
  'known session withdrawal leaves the executor revoking');
select is(atum.cloud_enrollment_handoff(current_setting('test.owner')::uuid,current_setting('test.enrollment')::uuid,'OWNER-ONE')->'enrollment'->>'state',
  'awaiting_trust','owner handoff fences cloud trust');
select is(atum.cloud_enrollment_trust(current_setting('test.controller')::uuid,current_setting('test.executor')::uuid,
  '{"report":"trusted","crossSigned":true,"backupReadable":true}')->>'state','active','trusted cross-signed backup activates enrollment');
select is(atum.cloud_controller_identity(current_setting('test.controller')::uuid,current_setting('test.executor')::uuid,current_setting('test.digest'))->>'agentPrincipal',
  current_setting('test.agent'),'identity is derived from the active executor binding');
select ok(exists(select 1 from jsonb_array_elements(
  atum.cloud_controller_assignments(current_setting('test.controller')::uuid,current_setting('test.digest'),null)->'assignments') as a
  where a->>'executorId'=current_setting('test.executor')),
  'controller receives its assigned active executor alongside its withdrawal tombstones');
select throws_ok($$select atum.cloud_controller_assignments('15900000-0000-4000-8000-000000000099',current_setting('test.digest'),null)$$,
  'P0001','matrix_denied','wrong controller cannot read assignments');

-- A cloud executor holds a lease only for an agent that answers in the cloud (0214).
select atum.matrix_agent_set_answering_mode(current_setting('test.owner')::uuid,current_setting('test.agent')::uuid,'cloud','local');
create temporary table lease on commit drop as
  select atum.cloud_controller_operation(current_setting('test.controller')::uuid,current_setting('test.digest'),'lease',current_setting('test.executor')::uuid,
    jsonb_build_object('operation','acquire','executorId',current_setting('test.executor'),'protocol',3,
      'readiness',jsonb_build_object('runtimeRevision','64d4840438','capabilities','["browser","files","models","shell"]'::jsonb,'definitionRevision',7))) r;
select is((select r->>'held' from lease),'true','supported trusted cloud runtime acquires one existing protocol-2-fenced lease');
select set_config('test.term',(select r->>'leaseToken' from lease),true);
select is((select r->'selection'->>'generation' from lease),'1','first cloud lease has durable selection generation');
select is(atum.cloud_controller_lease(current_setting('test.controller')::uuid,jsonb_build_object('operation','acquire','executorId',current_setting('test.executor'),
  'protocol',3,'readiness',jsonb_build_object('runtimeRevision','fffffffffff','capabilities','[]'::jsonb,'definitionRevision',1)))->>'reason',
  'upgrade_required','unsupported runtime is refused before a lease');

create temporary table claimed on commit drop as
  select atum.cloud_controller_operation(current_setting('test.controller')::uuid,current_setting('test.digest'),'invocations',current_setting('test.executor')::uuid,
    jsonb_build_object('operation','claim','executorId',current_setting('test.executor'),'roomId','!authority:test','eventId','$run',
      'requestHash',repeat('a',64),'senderDevice','OWNER-ONE','protocol',3,'admission','automatic','leaseToken',current_setting('test.term'))) r;
select is((select r->>'state' from claimed),'claimed','cloud claim preserves the existing automatic ledger transition');
select set_config('test.invocation',(select r->>'invocationId' from claimed),true);
create temporary table dispatched on commit drop as
  select atum.cloud_controller_operation(current_setting('test.controller')::uuid,current_setting('test.digest'),'invocations',current_setting('test.executor')::uuid,
    jsonb_build_object('operation','dispatch','executorId',current_setting('test.executor'),'roomId','!authority:test','eventId','$run',
      'requestHash',repeat('a',64),'senderDevice','OWNER-ONE','protocol',3,'admission','automatic','leaseToken',current_setting('test.term'),
      'invocationId',current_setting('test.invocation'))) r;
select is((select r->>'state' from dispatched),'dispatched','dispatch commits through the existing durable invocation ledger');
select is((select r->'budget'->>'firstAdmission' from dispatched),'false','wallet admission never starts a trial');
select is((select count(*) from atum.cloud_trials where owner=current_setting('test.owner')::uuid and offer_version=159),0::bigint,
  'dispatch creates no trial history');
select is((select r->>'capability' from dispatched),'cloud-hermes-turn','cloud response does not leak local capability type');
select set_config('test.token',(select r->'grants'->'model'->>'token' from dispatched),true);
select is(atum.cloud_model_grant_check(encode(extensions.digest(current_setting('test.token'),'sha256'),'hex'),current_setting('test.controller')::uuid,current_setting('test.digest'))->>'state',
  'active','live grant check hashes the textual base64url token and accepts its exact term');
select throws_ok($$select atum.cloud_controller_operation(current_setting('test.controller')::uuid,current_setting('test.digest'),'invocations',current_setting('test.executor')::uuid,
  jsonb_build_object('operation','dispatch','executorId',current_setting('test.executor'),'roomId','!authority:test','eventId','$run',
    'requestHash',repeat('a',64),'senderDevice','OWNER-ONE','protocol',3,'admission','automatic','leaseToken',current_setting('test.term'),'invocationId',current_setting('test.invocation')))$$,
  'P0001','matrix_denied','lost dispatch response cannot be replayed into a second run or grant');
update atum_private.matrix_executor_leases set expires_at=clock_timestamp()-interval '1 second' where agent=current_setting('test.agent')::uuid;
select is(atum.cloud_model_grant_check(encode(extensions.digest(current_setting('test.token'),'sha256'),'hex'),current_setting('test.controller')::uuid,current_setting('test.digest'))->>'state',
  'revoked','an expired lease term cuts the live grant before the task deadline');
select is((select count(*) from atum_private.cloud_model_grants where invocation=current_setting('test.invocation')::uuid),1::bigint,
  'one durable dispatch has exactly one model grant');

select is(atum.cloud_stop_request(current_setting('test.owner')::uuid,jsonb_build_object('requestId','15900000-0000-4000-8000-000000000088',
  'agentPrincipal',current_setting('test.agent'),'target',jsonb_build_object('kind','turn','roomId','!authority:test','eventId','$before')))->>'state',
  'stopped','idempotent stop request persists before a task has a claim');
select throws_ok($$select atum.cloud_controller_operation(current_setting('test.controller')::uuid,current_setting('test.digest'),'invocations',current_setting('test.executor')::uuid,
  jsonb_build_object('operation','claim','executorId',current_setting('test.executor'),'roomId','!authority:test','eventId','$before',
    'requestHash',repeat('b',64),'senderDevice','OWNER-ONE','protocol',3,'admission','automatic','leaseToken',current_setting('test.term')))$$,
  'P0001','matrix_denied','a stop before claim refuses a later cloud claim');
select is(atum.cloud_stop_turn(current_setting('test.owner')::uuid,current_setting('test.agent')::uuid,'!authority:test','$run')->>'state',
  'stop_requested','stop reaches a dispatched task');
select is(atum.cloud_controller_operation(current_setting('test.controller')::uuid,current_setting('test.digest'),'invocations',current_setting('test.executor')::uuid,
  jsonb_build_object('operation','recover','executorId',current_setting('test.executor'),'roomId','!authority:test','eventId','$run',
    'requestHash',repeat('a',64),'protocol',3))->>'state','stop_requested','controller recovery observes a durable stop request');
select is(atum.cloud_model_grant_check(encode(extensions.digest(current_setting('test.token'),'sha256'),'hex'),current_setting('test.controller')::uuid,current_setting('test.digest'))->>'state',
  'revoked','stop cuts the next model grant check');
select is(atum.cloud_controller_operation(current_setting('test.controller')::uuid,current_setting('test.digest'),'invocations',current_setting('test.executor')::uuid,
  jsonb_build_object('operation','complete','executorId',current_setting('test.executor'),'roomId','!authority:test','eventId','$run',
    'requestHash',repeat('a',64),'senderDevice','OWNER-ONE','protocol',3,'admission','automatic','invocationId',current_setting('test.invocation'),
    'outcome','stopped','usage',jsonb_build_object('computeSeconds',0)))->>'outcome','stopped','completion stores outcome and settles the bounded reservation');
select is((select state from atum.cloud_admission_reservations where id=(select (r->'budget'->>'reservationId')::uuid from dispatched)),'settled',
  'completion closes the CM reservation in the dispatch authority transaction');
update atum_private.cloud_disclosures set version=2 where kind='cloud';
select is(atum.cloud_controller_lease(current_setting('test.controller')::uuid,jsonb_build_object('operation','acquire','executorId',current_setting('test.executor'),
  'protocol',3,'readiness',jsonb_build_object('runtimeRevision','64d4840438','capabilities','["browser","files","models","shell"]'::jsonb,'definitionRevision',7)))->>'reason',
  'consent_required','a changed disclosure epoch blocks a later lease until owner acceptance');

select is(atum.cloud_execution_status(current_setting('test.owner')::uuid)->'scheduling'->>'reason','not_yet_supported',
  'execution status is explicit that scheduling has no implementation');
select is((select item->>'readiness' from jsonb_array_elements(atum.cloud_execution_status(current_setting('test.owner')::uuid)->'agents') item
  where item->>'agentPrincipal'=current_setting('test.agent2')),'offline','execution status includes active agents that have no enrollment');
select is(atum.cloud_disclosure(current_setting('test.owner')::uuid)->>'version','2',
  'disclosure endpoint exposes the active operator cloud version only');
select throws_ok($$select atum.cloud_enrollment_create(current_setting('test.owner')::uuid,jsonb_build_object(
  'requestId','15900000-0000-4000-8000-000000000099','kind','owner_reader','ownerDevice','OWNER-ONE','disclosureVersion',1))$$,
  'P0001','matrix_denied','unsupported owner-reader enrollment is refused before any executor is created');
select is(atum.cloud_enrollment_revoke(current_setting('test.owner')::uuid,current_setting('test.enrollment')::uuid)->'enrollment'->>'state','revoking',
  'owner revocation withdraws enrollment authority before MAS cleanup');
select is(atum.cloud_enrollment_revocation_binding(current_setting('test.owner')::uuid,current_setting('test.enrollment')::uuid)->>'sessionId','Session159',
  'MAS revoke binding exposes only the known session to service composition');
select is(atum.cloud_enrollment_revoked(current_setting('test.owner')::uuid,current_setting('test.enrollment')::uuid,'Session159')->'enrollment'->>'state','revoked',
  'confirmed MAS session revocation reaches terminal enrollment state');

update atum.principals set state='suspended' where id=current_setting('test.owner')::uuid;
select is(atum.cloud_model_grant_check(encode(extensions.digest(current_setting('test.token'),'sha256'),'hex'),current_setting('test.controller')::uuid,current_setting('test.digest'))->>'state',
  'revoked','a suspended owner never retains a grant');

select * from finish();
rollback;
